-- Unified, audited obligation removal with wallet-credit restoration.
-- Fully paid obligations are removed by deleting allocation mappings only:
-- the confirmed payment and net paid total remain unchanged. Released credit
-- is reallocated oldest-first to any remaining outstanding obligations.
-- Removing an instalment also removes all dependent obligations (including its
-- automatic late fee) deepest-first to avoid orphaned parent references.
-- Explicitly removed late fees are suppressed from automatic re-assessment by
-- the durable audit marker written below.

begin;

CREATE OR REPLACE FUNCTION private.reconcile_student_late_fees(p_student_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_parent record;
  v_fee record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid:=auth.uid();
  v_credit_released boolean:=false;
  v_deleted_allocations bigint:=0;
begin
  if p_student_id is null then
    raise exception 'Student id is required';
  end if;

  select nullif(setting_value #>> '{}','null')::date
    into v_grace
  from public.settings
  where setting_key='global_deadline_extension_date';

  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text,20261229));

  for v_parent in
    select o.* from public.obligations o
    where o.student_id=p_student_id and o.obligation_type='instalment'
    order by o.id for update
  loop
    select coalesce(dr.late_fee_minor,0) into v_fee_minor
    from public.deposit_rounds dr where dr.id=v_parent.deposit_round_id;

    v_overdue :=
      (v_grace is null or current_date>v_grace)
      and current_date>v_parent.due_at
      and greatest(
        v_parent.amount_minor
        -coalesce((
          select sum(greatest(0,w.amount_minor-coalesce((
            select sum(r.amount_minor) from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)))
          from public.obligation_waivers w where w.obligation_id=v_parent.id
        ),0)
        -coalesce((
          select sum(a.amount_minor)
          from public.payment_allocations a join public.payments p on p.id=a.payment_id
          where a.obligation_id=v_parent.id
            and p.status::text in ('confirmed','reversal')
            and p.payment_date<=v_parent.due_at
        ),0),
        0
      )>0
      and coalesce(v_fee_minor,0)>0;

    if v_overdue and not exists (
      select 1
      from public.audit_logs al
      where al.action_key='obligation_removed'
        and coalesce(al.metadata->'removed_late_fee_parent_ids','[]'::jsonb) ? v_parent.id::text
    ) then
      select o.id into v_fee from public.obligations o
      where o.student_id=p_student_id and o.obligation_type='late_fee'
        and o.parent_obligation_id=v_parent.id
      order by o.created_at,o.id limit 1 for update;

      if v_fee.id is null then
        insert into public.obligations(
          student_id,deposit_round_id,obligation_type,parent_obligation_id,
          description,amount_minor,due_at,created_by
        ) values(
          p_student_id,v_parent.deposit_round_id,'late_fee',v_parent.id,
          'Late fee: '||v_parent.description,v_fee_minor,current_date,v_actor
        ) returning id into v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_assessed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'amount_minor',v_fee_minor)
        );
      end if;
    else
      for v_fee in
        select o.id from public.obligations o
        where o.student_id=p_student_id and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.id for update
      loop
        if exists(select 1 from public.obligations child where child.parent_obligation_id=v_fee.id) then
          raise exception 'Cannot remove automatic late fee % because another obligation depends on it',v_fee.id;
        end if;

        delete from public.payment_allocations where obligation_id=v_fee.id;
        get diagnostics v_deleted_allocations = row_count;
        if v_deleted_allocations>0 then v_credit_released:=true; end if;
        delete from public.obligation_waiver_reinstatements r
        using public.obligation_waivers w
        where r.waiver_id=w.id and w.obligation_id=v_fee.id;
        delete from public.obligation_waivers where obligation_id=v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_removed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'reason','parent_no_longer_overdue')
        );
        delete from public.obligations where id=v_fee.id;
      end loop;
    end if;
  end loop;
  if v_credit_released then
    perform public.allocate_student_credit_oldest_first_internal(p_student_id);
  end if;
end
$function$;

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
  v_actor uuid:=public.require_super_admin();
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

REVOKE ALL ON FUNCTION public.admin_remove_student_obligation(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_remove_student_obligation(uuid,text) TO authenticated;

commit;
