-- 20261230152500_student_deletion_completes_the_login_and_can_resume.sql
--
-- Defect: a student deletion that failed halfway left a working login behind
-- with no way to finish it. admin_begin_student_deletion deleted every database
-- row, then the admin-delete-student edge function removed the storage files and
-- the Supabase Auth user. If that second step failed, the retry could not work:
-- the portal sends only student_id + confirm_name, the edge function looks the
-- student up first, and the row was already gone, so it answered
-- "Student not found" and the Auth user kept a working login forever.
--
-- What this migration does:
--   1. The login is deleted inside the same transaction as the rows, so the
--      account can never be left half deleted with a working login. The edge
--      function's own Auth deletion becomes a no-op (it already treats
--      "user not found" as deleted), and only storage files can remain
--      outstanding.
--   2. The function is resumable: if the student row is already gone but a
--      deletion job exists for that id, it returns the stored job (same
--      audit_id, same remaining storage list, same auth id) instead of raising
--      "Student not found", so a repeat of the same portal action finishes the
--      cleanup. This also makes a double-submitted delete harmless.
--   3. admin_get_student_deletion_job(student_id) reads the job for the portal,
--      so outstanding storage cleanup can be found without the student row.
--
-- The money guard, the money snapshot, the advisory lock and the row deletion
-- order from the earlier deletion migration are all kept; this migration carries
-- them so it is correct whether or not that one has been applied.
--
-- Existing data: no row is rewritten. Deletions already recorded in the audit
-- log are readable through the new function; nothing is re-run automatically.

create or replace function public.admin_begin_student_deletion(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_actor uuid:=public.require_permission('delete_students');
  v_student public.students%rowtype;
  v_profile public.profiles%rowtype;
  v_proof_files jsonb;
  v_audit_id bigint;
  v_payment_ids uuid[];
  v_obligation_ids uuid[];
  v_paid_total bigint;
  v_obligation_total bigint;
  v_waiver_total bigint;
  v_reinstatement_total bigint;
  v_refund_total bigint;
  v_balance bigint;
  v_credit bigint;
  v_money jsonb;
  v_existing record;
begin
  -- Resumable: the student row is already gone, so a previous attempt deleted
  -- the rows and stopped before the external cleanup. Hand back the stored job
  -- so the same action can finish it.
  if not exists(select 1 from public.students s where s.id=p_student_id) then
    select a.id,a.before_data,a.metadata into v_existing
    from public.audit_logs a
    where a.action_key='student_permanently_deleted'
      and a.entity_type='student'
      and a.entity_id=p_student_id::text
    order by a.id desc
    limit 1;
    if not found then
      raise exception 'Student not found';
    end if;
    return jsonb_build_object(
      'success',true,
      'resumed',true,
      'audit_id',v_existing.id,
      'student_name',coalesce(v_existing.before_data->>'full_name','Deleted student'),
      'storage_remaining',coalesce(v_existing.metadata->'external_cleanup'->'storage_remaining','[]'::jsonb),
      'auth_user_id',v_existing.metadata->'external_cleanup'->>'auth_user_id',
      'auth_pending',false,
      'auth_deleted',true
    );
  end if;

  -- Lock order: the per-student money advisory lock first, exactly as every
  -- other money path does, then rows.
  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text,20261229));

  select * into v_student from public.students where id=p_student_id for update;
  if not found then raise exception 'Student not found'; end if;
  select * into v_profile from public.profiles where id=v_student.profile_id for update;
  if not found then raise exception 'Student profile not found'; end if;
  if v_profile.id=v_actor then raise exception 'You cannot delete your own account'; end if;
  if v_profile.role<>'student'::public.app_role then raise exception 'Target is not a student account'; end if;

  select coalesce(sum(p.amount_minor),0)::bigint into v_paid_total
  from public.payments p
  where p.student_id=p_student_id and p.status::text in ('confirmed','reversal');

  select coalesce(sum(o.amount_minor),0)::bigint into v_obligation_total
  from public.obligations o
  where o.student_id=p_student_id;

  select coalesce(sum(w.amount_minor),0)::bigint into v_waiver_total
  from public.obligation_waivers w
  join public.obligations o on o.id=w.obligation_id
  where o.student_id=p_student_id;

  select coalesce(sum(r.amount_minor),0)::bigint into v_reinstatement_total
  from public.obligation_waiver_reinstatements r
  join public.obligation_waivers w on w.id=r.waiver_id
  join public.obligations o on o.id=w.obligation_id
  where o.student_id=p_student_id;

  select coalesce(sum(r.amount_minor),0)::bigint into v_refund_total
  from public.payment_refunds r
  where r.student_id=p_student_id;

  -- Money the portal still holds for this student: payments (net of reversals),
  -- minus obligations, plus waivers, minus reinstatements, minus refunds paid
  -- back out. get_student_money_ledger's running balance is the same sum without
  -- the refund term, so a fully refunded student reads as a positive balance
  -- there; the refund term is included here so a settled, refunded student can
  -- still be deleted.
  v_balance:=v_paid_total-v_obligation_total+v_waiver_total-v_reinstatement_total-v_refund_total;
  v_credit:=public.student_credit_minor(p_student_id);

  if v_balance<>0 or v_credit<>0 then
    raise exception 'This student still holds money in the portal (ledger balance EGP %, available credit EGP %). Refund or settle both to zero before deleting the account. Nothing was deleted.',
      to_char(v_balance::numeric/100,'FM999999990D00'),
      to_char(v_credit::numeric/100,'FM999999990D00')
      using errcode='23514';
  end if;

  select coalesce(array_agg(id),'{}'::uuid[]) into v_obligation_ids
  from public.obligations where student_id=p_student_id;
  select coalesce(array_agg(id),'{}'::uuid[]) into v_payment_ids
  from public.payments where student_id=p_student_id;

  select coalesce(jsonb_agg(jsonb_build_object('bucket',storage_bucket,'path',storage_path)),'[]'::jsonb)
    into v_proof_files
  from public.payment_proofs
  where student_id=p_student_id and storage_bucket is not null and storage_path is not null;

  -- Money snapshot: everything the deletion is about to erase, captured before
  -- the rows go. before_data is never rewritten by the delete edge function, so
  -- it survives as the recoverable record.
  v_money:=jsonb_build_object(
    'captured_at',now(),
    'paid_total_minor',v_paid_total,
    'obligation_total_minor',v_obligation_total,
    'waiver_total_minor',v_waiver_total,
    'waiver_reinstatement_total_minor',v_reinstatement_total,
    'refund_total_minor',v_refund_total,
    'ledger_balance_minor',v_balance,
    'available_credit_minor',v_credit,
    'payments',coalesce((
      select jsonb_agg(to_jsonb(p) order by p.created_at,p.id)
      from public.payments p where p.student_id=p_student_id
    ),'[]'::jsonb),
    'allocations',coalesce((
      select jsonb_agg(to_jsonb(a) order by a.created_at,a.id)
      from public.payment_allocations a
      where a.payment_id=any(v_payment_ids) or a.obligation_id=any(v_obligation_ids)
    ),'[]'::jsonb),
    'refunds',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at,r.id)
      from public.payment_refunds r where r.student_id=p_student_id
    ),'[]'::jsonb),
    'obligations',coalesce((
      select jsonb_agg(to_jsonb(o) order by o.created_at,o.id)
      from public.obligations o where o.student_id=p_student_id
    ),'[]'::jsonb),
    'waivers',coalesce((
      select jsonb_agg(to_jsonb(w) order by w.created_at,w.id)
      from public.obligation_waivers w
      where w.obligation_id=any(v_obligation_ids)
    ),'[]'::jsonb),
    'waiver_reinstatements',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at,r.id)
      from public.obligation_waiver_reinstatements r
      where r.waiver_id in (select w.id from public.obligation_waivers w where w.obligation_id=any(v_obligation_ids))
    ),'[]'::jsonb),
    'payment_proofs',coalesce((
      select jsonb_agg(jsonb_build_object(
        'id',pr.id,'claimed_amount_minor',pr.claimed_amount_minor,
        'approved_amount_minor',pr.approved_amount_minor,'status',pr.status,
        'storage_bucket',pr.storage_bucket,'storage_path',pr.storage_path,
        'submitted_at',pr.submitted_at,'reviewed_at',pr.reviewed_at
      ) order by pr.submitted_at,pr.id)
      from public.payment_proofs pr where pr.student_id=p_student_id
    ),'[]'::jsonb)
  );

  v_audit_id:=public.write_audit(
    'student_permanently_deleted','student',p_student_id::text,
    'Permanent deletion requested by Super Admin',
    jsonb_build_object(
      'full_name',v_profile.full_name,'email',v_profile.email,
      'student_number',v_student.student_number,'profile_id',v_profile.id,
      'money',v_money
    ),
    jsonb_build_object('database_rows_deleted',true,'external_cleanup','pending'),
    null,
    jsonb_build_object('deletion_job',true,'money_snapshot_recorded',true,'external_cleanup',
      jsonb_build_object('status','pending','storage_remaining',v_proof_files,
        'auth_user_id',v_profile.id,'auth_pending',false,'auth_deleted',true,'last_error',null))
  );

  -- 1. Allocations.
  delete from public.payment_allocations
  where payment_id=any(v_payment_ids) or obligation_id=any(v_obligation_ids);

  -- Proof rows go before the payments they point at (ON DELETE RESTRICT).
  delete from public.payment_proofs where student_id=p_student_id;

  -- 2. Payments and reversals.
  delete from public.payments where student_id=p_student_id;

  -- 3. Waiver reinstatements, then waivers.
  delete from public.obligation_waiver_reinstatements
  where waiver_id in (
    select id from public.obligation_waivers where obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  delete from public.impersonation_sessions where student_id=p_student_id;

  -- 4. Obligations.
  delete from public.obligations where student_id=p_student_id;

  -- Detach the student/profile FK, then delete profile and student.
  update public.students set profile_id=null where id=p_student_id;
  delete from public.profiles where id=v_profile.id;

  -- The login goes in this same transaction: a deletion that stops before the
  -- storage cleanup can never leave a working login behind.
  delete from auth.users where id=v_profile.id;

  delete from public.students where id=p_student_id;

  return jsonb_build_object('success',true,'audit_id',v_audit_id,
    'student_name',v_profile.full_name,'storage_remaining',v_proof_files,
    'auth_user_id',v_profile.id,'auth_pending',true,
    'money_snapshot_recorded',true,
    'auth_deleted',true,
    'ledger_balance_minor',v_balance,'available_credit_minor',v_credit);
end $function$;

revoke all on function public.admin_begin_student_deletion(uuid) from public, anon;
grant execute on function public.admin_begin_student_deletion(uuid) to authenticated, service_role;

create or replace function public.admin_get_student_deletion_job(p_student_id uuid)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_job record;
begin
  perform public.require_permission('delete_students');
  select a.id,a.before_data,a.metadata into v_job
  from public.audit_logs a
  where a.action_key='student_permanently_deleted'
    and a.entity_type='student'
    and a.entity_id=p_student_id::text
  order by a.id desc
  limit 1;
  if not found then
    return null;
  end if;
  return jsonb_build_object(
    'audit_id',v_job.id,
    'student_id',p_student_id,
    'student_name',v_job.before_data->>'full_name',
    'status',coalesce(v_job.metadata->'external_cleanup'->>'status','pending'),
    'storage_remaining',coalesce(v_job.metadata->'external_cleanup'->'storage_remaining','[]'::jsonb),
    'auth_user_id',v_job.metadata->'external_cleanup'->>'auth_user_id',
    'auth_deleted',coalesce((v_job.metadata->'external_cleanup'->>'auth_deleted')::boolean,false),
    'last_error',v_job.metadata->'external_cleanup'->>'last_error'
  );
end
$function$;

revoke all on function public.admin_get_student_deletion_job(uuid) from public, anon;
grant execute on function public.admin_get_student_deletion_job(uuid) to authenticated, service_role;
