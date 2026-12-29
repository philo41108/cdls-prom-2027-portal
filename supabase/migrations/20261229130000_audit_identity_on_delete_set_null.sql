-- Durable audit identity: preserve names independently of nullable FK references.
-- Existing audit rows and payloads are retained; only new identity columns are populated.
alter table public.audit_logs
  add column if not exists actor_name text,
  add column if not exists actor_student_number text,
  add column if not exists impersonated_student_name text,
  add column if not exists impersonated_student_number text;

-- Backfill current FK-backed identities.
update public.audit_logs a
set actor_name=p.full_name,
    actor_student_number=s.student_number
from public.profiles p
left join public.students s on s.profile_id=p.id
where a.actor_user_id=p.id
  and (a.actor_name is null or a.actor_student_number is null);

update public.audit_logs a
set impersonated_student_name=p.full_name,
    impersonated_student_number=s.student_number
from public.students s
join public.profiles p on p.id=s.profile_id
where a.impersonated_student_id=s.id
  and (a.impersonated_student_name is null or a.impersonated_student_number is null);

-- Recover identity for the two rows previously detached by the temporary workaround.
update public.audit_logs
set actor_name=coalesce(actor_name,metadata #>> '{actor_profile,full_name}'),
    actor_student_number=coalesce(actor_student_number,metadata #>> '{actor_profile,student_number}')
where metadata ? 'actor_profile'
  and (actor_name is null or actor_student_number is null);

update public.audit_logs
set impersonated_student_name=coalesce(impersonated_student_name,metadata #>> '{impersonated_student,full_name}'),
    impersonated_student_number=coalesce(impersonated_student_number,metadata #>> '{impersonated_student,student_number}')
where metadata ? 'impersonated_student'
  and (impersonated_student_name is null or impersonated_student_number is null);

-- Keep existing FK names; only change their delete behavior.
alter table public.audit_logs drop constraint if exists audit_logs_actor_user_id_fkey;
alter table public.audit_logs
  add constraint audit_logs_actor_user_id_fkey
  foreign key (actor_user_id) references public.profiles(id) on delete set null;

alter table public.audit_logs drop constraint if exists audit_logs_impersonated_student_id_fkey;
alter table public.audit_logs
  add constraint audit_logs_impersonated_student_id_fkey
  foreign key (impersonated_student_id) references public.students(id) on delete set null;

-- New audit events capture both identities at write time, so later deletion of
-- either referenced account never erases the human-readable audit trail.
create or replace function public.write_audit(
  p_action_key text,
  p_entity_type text,
  p_entity_id text,
  p_reason text default null,
  p_before jsonb default null,
  p_after jsonb default null,
  p_impersonated_student_id uuid default null,
  p_metadata jsonb default '{}'::jsonb
) returns bigint
language plpgsql security definer set search_path=''
as $function$
declare
  v_id bigint;
  v_actor uuid := (select auth.uid());
  v_actor_name text;
  v_actor_student_number text;
  v_impersonated_name text;
  v_impersonated_number text;
begin
  if v_actor is not null then
    select p.full_name,s.student_number
      into v_actor_name,v_actor_student_number
    from public.profiles p
    left join public.students s on s.profile_id=p.id
    where p.id=v_actor;
  end if;

  if p_impersonated_student_id is not null then
    select p.full_name,s.student_number
      into v_impersonated_name,v_impersonated_number
    from public.students s
    join public.profiles p on p.id=s.profile_id
    where s.id=p_impersonated_student_id;
  end if;

  insert into public.audit_logs(
    actor_type,actor_user_id,actor_name,actor_student_number,
    impersonated_student_id,impersonated_student_name,impersonated_student_number,
    action_key,entity_type,entity_id,reason,before_data,after_data,metadata
  ) values (
    case when v_actor is null then 'system'::public.audit_actor_type else 'user'::public.audit_actor_type end,
    v_actor,v_actor_name,v_actor_student_number,
    p_impersonated_student_id,v_impersonated_name,v_impersonated_number,
    p_action_key,p_entity_type,p_entity_id,p_reason,p_before,p_after,coalesce(p_metadata,'{}'::jsonb)
  ) returning id into v_id;
  return v_id;
end
$function$;

-- Rebuild the atomic database phase without mutating historical audit rows.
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
end $$;

revoke all on function public.admin_begin_student_deletion(uuid) from public, anon;
grant execute on function public.admin_begin_student_deletion(uuid) to authenticated, service_role;
