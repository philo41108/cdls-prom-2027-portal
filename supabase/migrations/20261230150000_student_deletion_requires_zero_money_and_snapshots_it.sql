-- 20261230150000_student_deletion_requires_zero_money_and_snapshots_it.sql
--
-- Defect: admin_begin_student_deletion erased every payment, reversal, refund,
-- allocation and obligation for a student with no check, and the audit row kept
-- only the student's name. Money that had been recorded was gone with no way to
-- recover the figures from the portal.
--
-- This migration:
--   1. takes the per-student money advisory lock before any row lock, so a
--      deletion cannot deadlock against a payment being recorded at the same
--      time (same lock, same key, same order as every other money path);
--   2. refuses the deletion unless the student's ledger balance and available
--      credit are both exactly zero;
--   3. writes a full money snapshot into audit_logs.before_data, which the
--      delete edge function never rewrites, so the erased money stays readable
--      from the audit record after the rows are gone.
--
-- The body below is the live production definition (captured 2026-12-30 with
-- pg_get_functiondef) with those three changes and nothing else. Permission
-- check, deletion order and the returned payload are unchanged.
--
-- Existing data: nothing is rewritten. Deletions that used to succeed and still
-- have a zero balance and zero credit keep working; a deletion of a student who
-- still holds money now fails with a message naming both figures. Historical
-- audit rows are untouched. The guard counts refunds as money out, so a student
-- whose payments were refunded back out is still deletable.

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
begin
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
        'auth_user_id',v_profile.id,'auth_pending',true,'last_error',null))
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
  delete from public.students where id=p_student_id;

  return jsonb_build_object('success',true,'audit_id',v_audit_id,
    'student_name',v_profile.full_name,'storage_remaining',v_proof_files,
    'auth_user_id',v_profile.id,'auth_pending',true,
    'money_snapshot_recorded',true,
    'ledger_balance_minor',v_balance,'available_credit_minor',v_credit);
end $function$;

revoke all on function public.admin_begin_student_deletion(uuid) from public, anon;
grant execute on function public.admin_begin_student_deletion(uuid) to authenticated, service_role;
