-- 20261230155500_password_reset_cannot_be_self_approved_and_can_be_reissued.sql
--
-- Defect, two halves:
--   1. Takeover. review_student_password_reset_request only required
--      view_students, which every committee member has by default. A member could
--      submit a reset request for any student whose number or email they knew,
--      approve it themselves, generate the recovery link and sign in as that
--      student. Nothing recorded who submitted a request, so nothing could catch
--      it.
--   2. Lockout. The recovery link is generated once and only shown once. If it
--      was lost before it was used, the request stayed approved with
--      reset_link_generated_at set, the edge function refused to generate another
--      ("shown only once"), and the student had no way back in.
--
-- What this migration does:
--   a. Approving or rejecting a reset request now requires
--      manage_password_reset_requests, which is off for committee members by
--      default. A super admin still always can, and can grant it per member.
--   b. Both submit RPCs record the signed-in submitter in a new submitted_by
--      column when there is one, and the reviewer cannot approve a request they
--      submitted.
--   c. admin_reissue_student_password_reset_link(request_id) clears the
--      generated-at marker on an approved request so the same request can
--      produce a fresh recovery link, and records the reissue in the audit log.
--
-- The submit RPCs are re-stated with the rate limit from
-- 20261230151000_scope_student_money_reads_and_throttle_password_resets.sql, so
-- this migration is correct only once that one is applied; the guard below
-- refuses to run otherwise.
--
-- Existing data: the new column is null on every existing row, which means "no
-- signed-in submitter known" - exactly what is true of them. No row is rewritten
-- and no existing request changes status.

do $guard$
begin
  if not exists(
    select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='assert_password_reset_rate_limit'
  ) then
    raise exception 'public.assert_password_reset_rate_limit is missing: apply 20261230151000_scope_student_money_reads_and_throttle_password_resets.sql first';
  end if;
  if position('manage_password_reset_requests' in pg_get_functiondef('public.review_student_password_reset_request(uuid,text)'::regprocedure))>0 then
    raise exception 'review_student_password_reset_request already requires manage_password_reset_requests';
  end if;
end $guard$;

alter table public.student_password_reset_requests
  add column if not exists submitted_by uuid references public.profiles(id) on delete set null;

comment on column public.student_password_reset_requests.submitted_by is
  'Profile of the signed-in account that submitted the request, when there was one. Null for an anonymous submission, which cannot be attributed.';

create or replace function public.submit_student_password_reset_request(p_student_number text, p_typed_name text, p_pressed_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_request_id uuid;
begin
  if p_student_number is null
     or length(btrim(p_student_number)) not between 1 and 64
     or p_typed_name is null
     or length(btrim(p_typed_name)) not between 1 and 160 then
    raise exception 'Enter your student number and name';
  end if;

  perform public.assert_password_reset_rate_limit(lower(btrim(p_student_number)),'student_number');

  insert into public.student_password_reset_requests(student_number,typed_name,requested_at,submitted_by)
  values(p_student_number,p_typed_name,clock_timestamp(),(select auth.uid()))
  on conflict (lower(btrim(student_number))) where status='pending'
  do nothing
  returning id into v_request_id;

  if v_request_id is null then
    return jsonb_build_object('success',true,'already_pending',true);
  end if;

  return jsonb_build_object(
    'success',true,
    'already_pending',false
  );
end
$function$;

create or replace function public.submit_student_password_reset_request_by_email(p_email text, p_typed_name text, p_pressed_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_request_id uuid;
  v_email text := btrim(coalesce(p_email,''));
begin
  if length(v_email) not between 3 and 254
     or position('@' in v_email) < 2
     or position(' ' in v_email) > 0
     or p_typed_name is null
     or length(btrim(p_typed_name)) not between 1 and 160 then
    raise exception 'Enter the email address on your account and your name';
  end if;

  perform public.assert_password_reset_rate_limit(lower(v_email),'email');

  insert into public.student_password_reset_requests(typed_email,typed_name,requested_at,submitted_by)
  values(v_email,p_typed_name,clock_timestamp(),(select auth.uid()))
  on conflict (lower(btrim(typed_email))) where status='pending'
  do nothing
  returning id into v_request_id;

  if v_request_id is null then
    return jsonb_build_object('success',true,'already_pending',true);
  end if;

  return jsonb_build_object('success',true,'already_pending',false);
end
$function$;

revoke all on function public.submit_student_password_reset_request(text,text,timestamp with time zone) from public;
grant execute on function public.submit_student_password_reset_request(text,text,timestamp with time zone) to anon, authenticated;
revoke all on function public.submit_student_password_reset_request_by_email(text,text,timestamp with time zone) from public;
grant execute on function public.submit_student_password_reset_request_by_email(text,text,timestamp with time zone) to anon, authenticated;

create or replace function public.review_student_password_reset_request(p_request_id uuid, p_decision text)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_actor uuid:=public.require_permission('manage_password_reset_requests');
  v_request public.student_password_reset_requests%rowtype;
  v_match_count integer;
  v_student_id uuid;
begin
  if p_request_id is null or p_decision is null or p_decision not in ('approve','reject') then
    raise exception 'A request and a valid decision are required';
  end if;

  select * into v_request
  from public.student_password_reset_requests
  where id=p_request_id
  for update;

  if not found or v_request.status<>'pending' then
    raise exception 'This password reset request is no longer pending';
  end if;

  if v_request.submitted_by is not null and v_request.submitted_by=v_actor then
    raise exception 'You cannot review a password reset request you submitted yourself.';
  end if;

  if p_decision='reject' then
    perform public.write_audit(
      'student_password_reset_request_rejected',
      'student_password_reset_request',
      v_request.id::text,
      null,
      jsonb_build_object(
        'student_number',v_request.student_number,
        'typed_email',v_request.typed_email,
        'typed_name',v_request.typed_name,
        'requested_at',v_request.requested_at,
        'submitted_by',v_request.submitted_by
      ),
      jsonb_build_object('status','rejected'),
      null,
      jsonb_build_object('source','student_initiated_password_reset')
    );

    delete from public.student_password_reset_requests
    where id=v_request.id;

    return jsonb_build_object('success',true,'decision','reject');
  end if;

  -- The committee checks the typed name manually. This lookup only resolves
  -- the entered identifier to an active student account after approval.
  if v_request.typed_email is not null
     and exists (
       select 1 from public.profiles p
       where lower(btrim(p.email))=lower(btrim(v_request.typed_email))
         and p.is_active and p.role<>'student'::public.app_role
     ) then
    raise exception 'This is a committee account. A super admin must reset it from Account management.';
  end if;

  if v_request.typed_email is not null
     and v_actor=(select p.id from public.profiles p where lower(btrim(p.email))=lower(btrim(v_request.typed_email))) then
    raise exception 'You cannot approve your own password reset request.';
  end if;

  select count(*)::integer
  into v_match_count
  from public.students s
  join public.profiles p on p.id=s.profile_id
  where (case when v_request.typed_email is not null
              then lower(btrim(p.email))=lower(btrim(v_request.typed_email))
              else lower(btrim(s.student_number))=lower(btrim(v_request.student_number))
         end)
    and s.is_active
    and p.role='student'::public.app_role
    and p.is_active;

  if v_match_count<>1 then
    raise exception 'The % does not identify exactly one active student account', case when v_request.typed_email is not null then 'registered email' else 'student number' end;
  end if;

  select s.id into v_student_id
  from public.students s
  join public.profiles p on p.id=s.profile_id
  where (case when v_request.typed_email is not null
              then lower(btrim(p.email))=lower(btrim(v_request.typed_email))
              else lower(btrim(s.student_number))=lower(btrim(v_request.student_number))
         end)
    and s.is_active
    and p.role='student'::public.app_role
    and p.is_active;

  update public.student_password_reset_requests
  set status='approved',
      reviewed_by=v_actor,
      reviewed_at=clock_timestamp(),
      resolved_student_id=v_student_id
  where id=v_request.id;

  perform public.write_audit(
    'student_password_reset_request_approved',
    'student_password_reset_request',
    v_request.id::text,
    null,
    jsonb_build_object(
      'student_number',v_request.student_number,
      'typed_email',v_request.typed_email,
      'typed_name',v_request.typed_name,
      'requested_at',v_request.requested_at,
      'submitted_by',v_request.submitted_by
    ),
    jsonb_build_object(
      'status','approved',
      'resolved_student_id',v_student_id
    ),
    null,
    jsonb_build_object('source','student_initiated_password_reset')
  );

  return jsonb_build_object(
    'success',true,
    'decision','approve',
    'request_id',v_request.id
  );
end
$function$;

revoke all on function public.review_student_password_reset_request(uuid,text) from public, anon;
grant execute on function public.review_student_password_reset_request(uuid,text) to authenticated;

create or replace function public.admin_reissue_student_password_reset_link(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_actor uuid:=public.require_permission('manage_password_reset_requests');
  v_request public.student_password_reset_requests%rowtype;
begin
  if p_request_id is null then
    raise exception 'A reset request is required';
  end if;

  select * into v_request
  from public.student_password_reset_requests
  where id=p_request_id
  for update;

  if not found then
    raise exception 'Password reset request not found';
  end if;
  if v_request.status<>'approved' then
    raise exception 'Only an approved request can issue a recovery link';
  end if;

  update public.student_password_reset_requests
  set reset_link_generated_at=null
  where id=p_request_id;

  perform public.write_audit(
    'student_password_reset_link_reissued','student_password_reset_request',p_request_id::text,
    'A recovery link was re-issued because the earlier one was lost or never delivered',
    jsonb_build_object('reset_link_generated_at',v_request.reset_link_generated_at),
    jsonb_build_object('reset_link_generated_at',null,'resolved_student_id',v_request.resolved_student_id),
    null,jsonb_build_object('source','admin_reissue_student_password_reset_link')
  );

  return jsonb_build_object(
    'success',true,
    'request_id',p_request_id,
    'resolved_student_id',v_request.resolved_student_id,
    'reset_link_generated_at',null
  );
end
$function$;

revoke all on function public.admin_reissue_student_password_reset_link(uuid) from public, anon;
grant execute on function public.admin_reissue_student_password_reset_link(uuid) to authenticated;
