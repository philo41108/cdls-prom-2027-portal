-- Preserve actor identity in audit metadata before clearing restrictive profile FK.
-- Correct the permanent-deletion transaction for the restrictive audit FK.
-- Existing audit events remain; only the student FK reference is cleared.
create or replace function public.admin_begin_student_deletion(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $$
declare
  v_actor uuid:=public.require_super_admin();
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

  select coalesce(jsonb_agg(jsonb_build_object(
    'bucket',storage_bucket,'path',storage_path
  )),'[]'::jsonb) into v_proof_files
  from public.payment_proofs where student_id=p_student_id
    and storage_bucket is not null and storage_path is not null;

  v_audit_id:=public.write_audit(
    'student_permanently_deleted','student',p_student_id::text,
    'Permanent deletion requested by Super Admin',
    jsonb_build_object(
      'full_name',v_profile.full_name,'email',v_profile.email,
      'student_number',v_student.student_number,'profile_id',v_profile.id
    ),
    jsonb_build_object('database_rows_deleted',true,'external_cleanup','pending'),
    null,
    jsonb_build_object(
      'deletion_job',true,
      'external_cleanup',jsonb_build_object(
        'status','pending','storage_remaining',v_proof_files,
        'auth_user_id',v_profile.id,'auth_pending',true,
        'last_error',null
      )
    )
  );

  -- 1. Allocations (including reversal allocations) must go before payments/obligations.
  delete from public.payment_allocations
  where payment_id=any(v_payment_ids) or obligation_id=any(v_obligation_ids);

  -- Proof rows refer to payments with ON DELETE RESTRICT. Detach the payment
  -- pointer now; proof records themselves are deleted in their requested later step.
  update public.payment_proofs set resulting_payment_id=null
  where student_id=p_student_id and resulting_payment_id=any(v_payment_ids);

  -- 2. Payments and reversals. All rows for this student are deleted in one statement
  -- so the self-referencing reversal FK is checked against the final statement state.
  delete from public.payments where student_id=p_student_id;

  -- 3. Waiver reinstatements, then waivers (their FK requires this order).
  delete from public.obligation_waiver_reinstatements
  where waiver_id in (
    select id from public.obligation_waivers where obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  -- 4. Proof rows. Storage objects are removed by the Edge Function after commit.
  delete from public.payment_proofs where student_id=p_student_id;

  -- Impersonation references must be cleared before the student row can be removed.
  delete from public.impersonation_sessions where student_id=p_student_id;

  -- 5. Obligations, including nested late fees, as one set to satisfy parent FK.
  delete from public.obligations where student_id=p_student_id;

  -- 6-7. The student.profile_id FK is RESTRICT, so detach it first. This permits
  -- the requested profile-then-student delete order without changing other rows.
  update public.students set profile_id=null where id=p_student_id;
  -- Historical audit events keep their action/reason and entity id; clear only the
  -- restrictive impersonated-student FK so the student's row can be removed.
  update public.audit_logs
  set metadata=jsonb_set(
        metadata,
        '{impersonated_student}',
        jsonb_build_object(
          'full_name',v_profile.full_name,
          'student_number',v_student.student_number
        ),
        true
      ),
      impersonated_student_id=null
  where impersonated_student_id=p_student_id;

  -- Preserve the identity of the profile that acted in its own audit events.
  -- Only metadata and the restrictive actor FK are changed on these historical rows.
  update public.audit_logs
  set metadata=jsonb_set(
        metadata,
        '{actor_profile}',
        jsonb_build_object(
          'full_name',v_profile.full_name,
          'student_number',v_student.student_number
        ),
        true
      ),
      actor_user_id=null
  where actor_user_id=v_profile.id;

  delete from public.profiles where id=v_profile.id;
  delete from public.students where id=p_student_id;

  return jsonb_build_object(
    'success',true,'audit_id',v_audit_id,
    'student_name',v_profile.full_name,
    'storage_remaining',v_proof_files,
    'auth_user_id',v_profile.id,
    'auth_pending',true
  );
end $$;

revoke all on function public.admin_begin_student_deletion(uuid) from public, anon;
grant execute on function public.admin_begin_student_deletion(uuid) to authenticated, service_role;
