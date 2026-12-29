-- Function-body guardrail (2026-12-29): an earlier draft accidentally removed the per-student credit reallocation loop from admin_delete_deposit_round and changed additional logic in admin_begin_student_deletion and admin_begin_committee_account_deletion. Those regressions were caught by comparing against production pg_get_functiondef. The corrected permission-only rule is strict: for an existing function, change only its authorization guard line; preserve every other line and behavior.
-- Baseline limitation: admin_begin_student_deletion and admin_begin_committee_account_deletion are not defined in main's migrations; for those two functions, the production pg_get_functiondef dump is the only baseline, not repository migration history.
-- Expand committee permissions to cover the current money and deletion capabilities.
-- New capabilities are denied to committee members by default; Super Admins remain
-- authorized through has_permission(). Individual overrides continue to use the
-- existing user_permission_overrides table consulted by has_permission().

begin;

insert into public.permission_catalog(permission_key,description,is_sensitive)
values
 ('delete_deposit_rounds','Delete a deposit round and return its allocations to student credit.',true),
 ('refund_student_credit','Issue an exact-amount refund from available student credit. Reserved until a refund action is implemented.',true),
 ('edit_extra_charge_amount','Edit the amount of an individual extra charge.',true),
 ('remove_student_obligations','Remove an extra charge or other student obligation and reconcile released credit.',true),
 ('delete_students','Permanently delete a student account and its attached records.',true),
 ('delete_committee_accounts','Permanently delete a committee login while retaining financial and audit history.',true)
on conflict(permission_key) do update
set description=excluded.description,is_sensitive=excluded.is_sensitive;

insert into public.role_permissions(role,permission_key,is_enabled)
values
 ('committee_member'::public.app_role,'delete_deposit_rounds',false),
 ('committee_member'::public.app_role,'refund_student_credit',false),
 ('committee_member'::public.app_role,'edit_extra_charge_amount',false),
 ('committee_member'::public.app_role,'remove_student_obligations',false),
 ('committee_member'::public.app_role,'delete_students',false),
 ('committee_member'::public.app_role,'delete_committee_accounts',false)
on conflict(role,permission_key) do nothing;

update public.permission_catalog
set description='Edit deposit round details, including amounts where allocation rules permit, and future payment schedule settings.'
where permission_key='edit_payment_schedule';

CREATE OR REPLACE FUNCTION public.admin_begin_student_deletion(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('delete_students');
  v_student public.students%rowtype;
  v_profile public.profiles%rowtype;
  v_proof_files jsonb;
  v_audit_id bigint;
  v_payment_ids uuid[];
  v_obligation_ids uuid[];
begin
  select * into v_student from public.students where id=p_student_id for update;
  if not found then raise exception 'Student not found'; end if;
  select * into v_profile from public.profiles where id=v_student.profile_id for update;
  if not found then raise exception 'Student profile not found'; end if;
  if v_profile.id=v_actor then raise exception 'You cannot delete your own account'; end if;
  if v_profile.role<>'student'::public.app_role then raise exception 'Target is not a student account'; end if;

  select coalesce(array_agg(id),'{}'::uuid[]) into v_obligation_ids
  from public.obligations where student_id=p_student_id;
  select coalesce(array_agg(id),'{}'::uuid[]) into v_payment_ids
  from public.payments where student_id=p_student_id;

  select coalesce(jsonb_agg(jsonb_build_object('bucket',storage_bucket,'path',storage_path)),'[]'::jsonb)
    into v_proof_files
  from public.payment_proofs
  where student_id=p_student_id and storage_bucket is not null and storage_path is not null;

  v_audit_id:=public.write_audit(
    'student_permanently_deleted','student',p_student_id::text,
    'Permanent deletion requested by Super Admin',
    jsonb_build_object('full_name',v_profile.full_name,'email',v_profile.email,
      'student_number',v_student.student_number,'profile_id',v_profile.id),
    jsonb_build_object('database_rows_deleted',true,'external_cleanup','pending'),
    null,
    jsonb_build_object('deletion_job',true,'external_cleanup',
      jsonb_build_object('status','pending','storage_remaining',v_proof_files,
        'auth_user_id',v_profile.id,'auth_pending',true,'last_error',null))
  );

  -- 1. Allocations.
  delete from public.payment_allocations
  where payment_id=any(v_payment_ids) or obligation_id=any(v_obligation_ids);

  -- Preserve proof records until their ordered deletion step; detach payment FK.
  update public.payment_proofs set resulting_payment_id=null
  where student_id=p_student_id and resulting_payment_id=any(v_payment_ids);

  -- 2. Payments and reversals.
  delete from public.payments where student_id=p_student_id;

  -- 3. Waiver reinstatements, then waivers.
  delete from public.obligation_waiver_reinstatements
  where waiver_id in (
    select id from public.obligation_waivers where obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  -- 4. Proof rows. Storage files are removed after this transaction commits.
  delete from public.payment_proofs where student_id=p_student_id;

  delete from public.impersonation_sessions where student_id=p_student_id;

  -- 5. Obligations.
  delete from public.obligations where student_id=p_student_id;

  -- Detach the student/profile FK, then delete profile and student.
  update public.students set profile_id=null where id=p_student_id;
  delete from public.profiles where id=v_profile.id;
  delete from public.students where id=p_student_id;

  return jsonb_build_object('success',true,'audit_id',v_audit_id,
    'student_name',v_profile.full_name,'storage_remaining',v_proof_files,
    'auth_user_id',v_profile.id,'auth_pending',true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_begin_committee_account_deletion(p_user_id uuid, p_confirm_name text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('delete_committee_accounts');
 v_target public.profiles%rowtype;
 v_admin_count integer;
 v_audit_id bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended('committee-account-deletion',0));
 if p_user_id is null or p_user_id=v_actor then
   raise exception 'You cannot delete the account currently signed in';
 end if;
 if nullif(trim(coalesce(p_reason,'')),'') is null then
   raise exception 'A deletion reason is required';
 end if;
 select * into v_target from public.profiles where id=p_user_id for update;
 if not found then raise exception 'Committee account not found'; end if;
 if v_target.role not in ('committee_member'::public.app_role,'super_admin'::public.app_role) then
   raise exception 'Only committee accounts can be deleted here';
 end if;
 if v_target.full_name is distinct from coalesce(p_confirm_name,'') then
   raise exception 'Typed name does not match';
 end if;
 if not v_target.is_active then raise exception 'Committee account is already inactive'; end if;
 if v_target.role='super_admin'::public.app_role then
   select count(*) into v_admin_count from public.profiles
   where role='super_admin'::public.app_role and is_active;
   if v_admin_count<=1 then raise exception 'Cannot delete the last active administrator'; end if;
 end if;
 update public.profiles set is_active=false,updated_at=now() where id=p_user_id;
 v_audit_id:=public.write_audit(
  'committee_account_deletion_started','committee_account',p_user_id::text,
  trim(p_reason),
  jsonb_build_object('id',v_target.id,'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role,'is_active',true),
  jsonb_build_object('profile_inactive',true,'auth_deletion_pending',true,'profile_retained',true)
 );
 return jsonb_build_object('success',true,'audit_id',v_audit_id,'auth_user_id',p_user_id,
  'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_delete_deposit_round(p_round_id uuid, p_reason text DEFAULT 'Deposit round deleted'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('delete_deposit_rounds');
  v_round public.deposit_rounds%rowtype;
  v_obligation_ids uuid[];
  v_student_ids uuid[];
  v_allocation_total bigint:=0;
  v_allocation_count integer:=0;
  v_before jsonb;
  v_student_id uuid;
begin
  if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  select * into v_round from public.deposit_rounds where id=p_round_id for update;
  if not found then raise exception 'Deposit round not found'; end if;

  -- Materialize any due late fees before collecting the round's obligations.
  for v_student_id in
    select distinct student_id from public.obligations
    where deposit_round_id=p_round_id order by student_id
  loop
    perform * from public.get_student_money_ledger(v_student_id);
  end loop;

  select coalesce(array_agg(id),'{}'::uuid[]),
         coalesce(array_agg(distinct student_id),'{}'::uuid[])
    into v_obligation_ids,v_student_ids
  from public.obligations where deposit_round_id=p_round_id;

  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_student_ids) x order by x;
  perform 1 from public.obligations where id=any(v_obligation_ids)
  order by student_id,id for update;

  select coalesce(sum(a.amount_minor),0),count(*) into v_allocation_total,v_allocation_count
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids)
     or a.reverses_allocation_id in (
       select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
     );

  v_before:=jsonb_build_object('round',to_jsonb(v_round),'obligation_ids',to_jsonb(v_obligation_ids),
    'student_ids',to_jsonb(v_student_ids),'allocation_rows',v_allocation_count,
    'allocation_net_minor',v_allocation_total);

  -- Reversal allocation rows first because reverses_allocation_id is RESTRICT.
  delete from public.payment_allocations a
  where a.reverses_allocation_id in (
    select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
  ) or (a.obligation_id=any(v_obligation_ids) and a.reverses_allocation_id is not null);

  delete from public.payment_allocations where obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (select w.id from public.obligation_waivers w where w.obligation_id=any(v_obligation_ids));
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  -- Late fees are children of instalments, so delete children first.
  delete from public.obligations where id=any(v_obligation_ids) and obligation_type='late_fee';
  delete from public.obligations where id=any(v_obligation_ids);
  delete from public.deposit_rounds where id=p_round_id;

  perform public.write_audit('deposit_round_deleted','deposit_round',p_round_id::text,trim(p_reason),
    v_before,jsonb_build_object('deleted',true,'obligation_count',cardinality(v_obligation_ids),
      'allocation_rows_removed',v_allocation_count,
      'allocation_net_minor_returned_to_credit',v_allocation_total,
      'payments_changed',false,'statement_cash_lines_changed',false));

  for v_student_id in select unnest(v_student_ids) order by 1 loop
    perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  return jsonb_build_object('success',true,'round_id',p_round_id,
    'obligation_count',cardinality(v_obligation_ids),'allocation_rows_removed',v_allocation_count,
    'allocation_net_minor_returned_to_credit',v_allocation_total,'payments_changed',false);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_remove_student_obligation(
  p_obligation_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('remove_student_obligations');
  v_student_id uuid;
  v_target public.obligations%rowtype;
  v_delete_order uuid[];
  v_obligation_ids uuid[];
  v_obligations_before jsonb;
  v_allocations_before jsonb;
  v_waivers_before jsonb;
  v_before jsonb;
  v_late_fee_parent_ids jsonb;
  v_allocation_rows integer:=0;
  v_allocation_net bigint:=0;
  v_paid_total_before bigint:=0;
  v_paid_total_after bigint:=0;
  v_reallocated bigint:=0;
  v_available_credit bigint:=0;
  v_id uuid;
begin
  if p_obligation_id is null then
    raise exception 'Obligation id is required';
  end if;
  if coalesce(trim(p_reason),'')='' then
    raise exception 'A removal reason is required';
  end if;

  select o.student_id into v_student_id
  from public.obligations o
  where o.id=p_obligation_id;
  if not found then
    raise exception 'Obligation not found';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_student_id::text,20261229));
  perform 1 from public.students s where s.id=v_student_id for update;

  select * into v_target
  from public.obligations o
  where o.id=p_obligation_id
  for update;
  if not found then
    raise exception 'Obligation not found';
  end if;

  -- Collect the selected obligation and every dependent descendant. The path
  -- guard protects the traversal even if malformed parent links exist.
  with recursive descendants(id,depth,path) as (
    select o.id,0,array[o.id]::uuid[]
    from public.obligations o
    where o.id=p_obligation_id
    union all
    select child.id,d.depth+1,d.path||child.id
    from public.obligations child
    join descendants d on child.parent_obligation_id=d.id
    where not child.id=any(d.path)
  )
  select array_agg(id order by depth desc,id)
    into v_delete_order
  from descendants;

  if coalesce(cardinality(v_delete_order),0)=0 then
    raise exception 'Obligation not found';
  end if;
  v_obligation_ids:=v_delete_order;

  perform 1 from public.obligations o
  where o.id=any(v_obligation_ids)
  order by o.id
  for update;

  select coalesce(jsonb_agg(to_jsonb(o) order by o.created_at,o.id),'[]'::jsonb)
    into v_obligations_before
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select count(*)::integer,coalesce(sum(a.amount_minor),0)::bigint
    into v_allocation_rows,v_allocation_net
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
    into v_allocations_before
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'waiver',to_jsonb(w),
      'reinstatements',coalesce((
        select jsonb_agg(to_jsonb(r) order by r.created_at,r.id)
        from public.obligation_waiver_reinstatements r
        where r.waiver_id=w.id
      ),'[]'::jsonb)
    ) order by w.created_at,w.id
  ),'[]'::jsonb)
    into v_waivers_before
  from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(o.parent_obligation_id::text order by o.id)
    filter(where o.obligation_type='late_fee' and o.parent_obligation_id is not null),'[]'::jsonb)
    into v_late_fee_parent_ids
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_before
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  v_before:=jsonb_build_object(
    'student_id',v_student_id,
    'target_obligation_id',p_obligation_id,
    'target_obligation_type',v_target.obligation_type,
    'obligations',v_obligations_before,
    'allocations',v_allocations_before,
    'waivers_and_reinstatements',v_waivers_before,
    'allocation_rows',v_allocation_rows,
    'allocation_net_minor',v_allocation_net,
    'net_paid_total_minor',v_paid_total_before
  );

  -- Reversal allocation rows reference their original allocation rows with
  -- ON DELETE RESTRICT, so remove those children before the base allocations.
  delete from public.payment_allocations r
  where r.reverses_allocation_id in (
    select base.id
    from public.payment_allocations base
    where base.obligation_id=any(v_obligation_ids)
  );
  delete from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (
    select w.id from public.obligation_waivers w
    where w.obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  -- The recursive list is deepest-first, satisfying the self-referencing FK.
  foreach v_id in array v_delete_order loop
    delete from public.obligations where id=v_id;
  end loop;

  -- Do not leave released money idle when other obligations remain due.
  v_reallocated:=public.allocate_student_credit_oldest_first_internal(v_student_id);

  select coalesce(sum(public.payment_unallocated_minor(p.id)),0)::bigint
    into v_available_credit
  from public.payments p
  where p.student_id=v_student_id and p.status='confirmed';

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_after
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  if v_paid_total_after is distinct from v_paid_total_before then
    raise exception 'Obligation removal unexpectedly changed the student paid total';
  end if;

  perform public.write_audit(
    'obligation_removed',
    'obligation',
    p_obligation_id::text,
    trim(p_reason),
    v_before,
    jsonb_build_object(
      'removed',true,
      'removed_obligation_ids',to_jsonb(v_delete_order),
      'removed_obligation_count',cardinality(v_delete_order),
      'allocation_rows_removed',v_allocation_rows,
      'released_allocation_net_minor',v_allocation_net,
      'reallocated_to_other_obligations_minor',v_reallocated,
      'available_credit_minor',v_available_credit,
      'net_paid_total_before_minor',v_paid_total_before,
      'net_paid_total_after_minor',v_paid_total_after,
      'paid_total_changed',false,
      'removed_late_fee_parent_ids',v_late_fee_parent_ids
    )
  );

  return jsonb_build_object(
    'success',true,
    'student_id',v_student_id,
    'removed_obligation_id',p_obligation_id,
    'removed_obligation_count',cardinality(v_delete_order),
    'allocation_rows_removed',v_allocation_rows,
    'released_allocation_net_minor',v_allocation_net,
    'reallocated_to_other_obligations_minor',v_reallocated,
    'available_credit_minor',v_available_credit,
    'net_paid_total_before_minor',v_paid_total_before,
    'net_paid_total_after_minor',v_paid_total_after,
    'paid_total_changed',false
  );
end
$function$;

create or replace function public.admin_update_student_extra_charge_amount(
 p_obligation_id uuid,p_amount_minor bigint,p_reason text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare
 v_actor uuid:=public.require_permission('edit_extra_charge_amount');
 v_student_id uuid;
 v_target public.obligations%rowtype;
 v_net_allocated bigint:=0;
 v_excess bigint:=0;
 v_release bigint:=0;
 v_released bigint:=0;
 v_base record;
 v_reallocated bigint:=0;
 v_credit bigint:=0;
 v_paid_total_before bigint:=0;
 v_paid_total_after bigint:=0;
 v_wallet_allocated_after bigint:=0;
 v_wallet_total_after bigint:=0;
 v_outstanding_before bigint:=0;
 v_outstanding_after bigint:=0;
 v_net_allocated_after bigint:=0;
 v_allocations_before jsonb;
 v_allocations_after jsonb;
 v_before jsonb;
 v_after jsonb;
begin
 if p_obligation_id is null or p_amount_minor is null or p_amount_minor<=0 then
  raise exception 'Obligation and positive amount are required';
 end if;
 if coalesce(trim(p_reason),'')='' then
  raise exception 'A reason is required';
 end if;

 select o.student_id into v_student_id
 from public.obligations o
 where o.id=p_obligation_id;
 if not found then
  raise exception 'Extra charge not found';
 end if;

 perform pg_advisory_xact_lock(hashtextextended(v_student_id::text,20261229));
 perform 1 from public.students s where s.id=v_student_id for update;
 if not found then
  raise exception 'Student not found';
 end if;

 select * into v_target
 from public.obligations o
 where o.id=p_obligation_id
 for update;
 if not found then
  raise exception 'Extra charge not found';
 end if;
 if v_target.obligation_type<>'adjustment' or v_target.deposit_round_id is not null
    or v_target.parent_obligation_id is not null then
  raise exception 'Only an individual extra charge can be edited here';
 end if;

 v_outstanding_before:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_net_allocated
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
 into v_allocations_before
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(sum(p.amount_minor),0)::bigint
 into v_paid_total_before
 from public.payments p
 where p.student_id=v_student_id
   and p.status::text in ('confirmed','reversal');

 v_before:=jsonb_build_object(
  'student_id',v_student_id,
  'obligation',to_jsonb(v_target),
  'allocations',v_allocations_before,
  'net_allocated_minor',v_net_allocated,
  'outstanding_minor',v_outstanding_before,
  'net_paid_total_minor',v_paid_total_before
 );

 -- An edit changes the current positive allocation rows in place. It does not
 -- create payment-reversal rows; those remain reserved for reversing payments.
 if v_net_allocated>p_amount_minor then
  v_excess:=v_net_allocated-p_amount_minor;
  for v_base in
   select a.id,a.amount_minor
   from public.payment_allocations a
   join public.payments p on p.id=a.payment_id
   where a.obligation_id=p_obligation_id
     and a.reverses_allocation_id is null
     and a.amount_minor>0
     and p.status='confirmed'
     and not exists(
       select 1 from public.payments pr
       where pr.reverses_payment_id=p.id and pr.status='reversal'
     )
   order by a.created_at desc,a.id desc
   for update of a
  loop
   exit when v_excess<=0;
   v_release:=least(v_excess,v_base.amount_minor);
   if v_release>0 then
    if v_release=v_base.amount_minor then
     delete from public.payment_allocations where id=v_base.id;
    else
     update public.payment_allocations
     set amount_minor=amount_minor-v_release
     where id=v_base.id;
    end if;
    v_excess:=v_excess-v_release;
    v_released:=v_released+v_release;
   end if;
  end loop;
  if v_excess>0 then
   raise exception 'Could not safely release the excess allocation. No changes were saved.';
  end if;
 end if;

 update public.obligations
 set amount_minor=p_amount_minor
 where id=p_obligation_id;

 -- Apply released and previously available credit oldest-first. Any unfunded
 -- increase remains outstanding; no payment amount is changed.
 v_reallocated:=public.allocate_student_credit_oldest_first_internal(v_student_id);

 v_outstanding_after:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_net_allocated_after
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(sum(public.payment_unallocated_minor(p.id)),0)::bigint
 into v_credit
 from public.payments p
 where p.student_id=v_student_id and p.status='confirmed';

 select coalesce(sum(p.amount_minor),0)::bigint
 into v_paid_total_after
 from public.payments p
 where p.student_id=v_student_id
   and p.status::text in ('confirmed','reversal');

 if v_paid_total_after is distinct from v_paid_total_before then
  raise exception 'The paid total changed unexpectedly. No changes were saved.';
 end if;

 -- Wallet reconciliation: net paid equals net allocations plus available credit.
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_wallet_allocated_after
 from public.payment_allocations a
 join public.payments p on p.id=a.payment_id
 where p.student_id=v_student_id;
 v_wallet_total_after:=v_wallet_allocated_after+v_credit;
 if v_wallet_total_after is distinct from v_paid_total_after then
  raise exception 'The student wallet did not reconcile. No changes were saved.';
 end if;
 if v_net_allocated_after>p_amount_minor then
  raise exception 'The charge allocation exceeds the updated amount. No changes were saved.';
 end if;

 select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
 into v_allocations_after
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select to_jsonb(o) into v_after
 from public.obligations o
 where o.id=p_obligation_id;

 v_after:=jsonb_build_object(
  'obligation',v_after,
  'allocations',v_allocations_after,
  'net_allocated_minor',v_net_allocated_after,
  'outstanding_minor',v_outstanding_after,
  'released_allocation_minor',v_released,
  'reallocated_to_obligations_minor',v_reallocated,
  'available_credit_minor',v_credit,
  'net_paid_total_before_minor',v_paid_total_before,
  'net_paid_total_after_minor',v_paid_total_after,
  'wallet_allocated_after_minor',v_wallet_allocated_after,
  'wallet_total_after_minor',v_wallet_total_after,
  'wallet_reconciled',true,
  'paid_total_changed',false,
  'allocation_policy','edit current allocation rows in place; release excess; reallocate available credit oldest-first'
 );

 perform public.write_audit(
  'student_extra_charge_amount_updated','obligation',p_obligation_id::text,
  trim(p_reason),v_before,v_after
 );

 return jsonb_build_object(
  'success',true,
  'student_id',v_student_id,
  'obligation_id',p_obligation_id,
  'old_amount_minor',v_target.amount_minor,
  'new_amount_minor',p_amount_minor,
  'released_allocation_minor',v_released,
  'reallocated_to_obligations_minor',v_reallocated,
  'available_credit_minor',v_credit,
  'outstanding_before_minor',v_outstanding_before,
  'outstanding_after_minor',v_outstanding_after,
  'net_paid_total_before_minor',v_paid_total_before,
  'net_paid_total_after_minor',v_paid_total_after,
  'wallet_allocated_after_minor',v_wallet_allocated_after,
  'wallet_total_after_minor',v_wallet_total_after,
  'wallet_reconciled',true,
  'paid_total_changed',false
 );
end
$$;

commit;
