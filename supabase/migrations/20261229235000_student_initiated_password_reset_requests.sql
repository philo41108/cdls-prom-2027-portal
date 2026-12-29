-- Student-initiated password reset requests.
-- The student supplies only the typed student number, typed name and click
-- timestamp. The timestamp is captured by the sign-in screen and remains an
-- unverified claim. Nothing is verified
-- here and no recovery link is created by this migration or submission RPC.

begin;

create table public.student_password_reset_requests (
  id uuid primary key default gen_random_uuid(),
  student_number text not null
    check (length(btrim(student_number)) between 1 and 64),
  typed_name text not null
    check (length(btrim(typed_name)) between 1 and 160),
  requested_at timestamptz not null default clock_timestamp(),
  status text not null default 'pending'
    check (status in ('pending','approved')),
  reviewed_by uuid,
  reviewed_at timestamptz,
  resolved_student_id uuid,
  reset_link_generated_at timestamptz,
  constraint student_password_reset_requests_review_state_check check (
    (status='pending' and reviewed_by is null and reviewed_at is null
      and resolved_student_id is null and reset_link_generated_at is null)
    or
    (status='approved' and reviewed_by is not null and reviewed_at is not null
      and resolved_student_id is not null)
  )
);

comment on table public.student_password_reset_requests is
  'Unverified student-initiated password reset claims; only the typed student number, typed name and request timestamp are student-supplied.';

create unique index student_password_reset_requests_one_open_per_student_idx
  on public.student_password_reset_requests (lower(btrim(student_number)))
  where status='pending';

create index student_password_reset_requests_pending_time_idx
  on public.student_password_reset_requests (requested_at)
  where status='pending';

alter table public.student_password_reset_requests enable row level security;

create policy student_password_reset_requests_committee_read
  on public.student_password_reset_requests
  for select
  to authenticated
  using (public.has_permission('view_students'));

revoke all on table public.student_password_reset_requests from public, anon, authenticated;
grant select on table public.student_password_reset_requests to authenticated;

create or replace function public.submit_student_password_reset_request(
  p_student_number text,
  p_typed_name text,
  p_pressed_at timestamptz
)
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
     or length(btrim(p_typed_name)) not between 1 and 160
     or p_pressed_at is null then
    raise exception 'Enter your student number and name';
  end if;

  insert into public.student_password_reset_requests(student_number,typed_name,requested_at)
  values(p_student_number,p_typed_name,p_pressed_at)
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

create or replace function public.review_student_password_reset_request(
  p_request_id uuid,
  p_decision text
)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_actor uuid:=public.require_permission('view_students');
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

  if p_decision='reject' then
    perform public.write_audit(
      'student_password_reset_request_rejected',
      'student_password_reset_request',
      v_request.id::text,
      null,
      jsonb_build_object(
        'student_number',v_request.student_number,
        'typed_name',v_request.typed_name,
        'requested_at',v_request.requested_at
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
  -- the entered student number to an active student account after approval.
  select count(*)::integer
  into v_match_count
  from public.students s
  join public.profiles p on p.id=s.profile_id
  where lower(btrim(s.student_number))=lower(btrim(v_request.student_number))
    and s.is_active
    and p.role='student'::public.app_role
    and p.is_active;

  if v_match_count<>1 then
    raise exception 'The student number does not identify exactly one active student account';
  end if;

  select s.id into v_student_id
  from public.students s
  join public.profiles p on p.id=s.profile_id
  where lower(btrim(s.student_number))=lower(btrim(v_request.student_number))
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
      'typed_name',v_request.typed_name,
      'requested_at',v_request.requested_at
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

revoke all on function public.submit_student_password_reset_request(text,text,timestamptz) from public;
grant execute on function public.submit_student_password_reset_request(text,text,timestamptz) to anon,authenticated;

revoke all on function public.review_student_password_reset_request(uuid,text) from public,anon;
grant execute on function public.review_student_password_reset_request(uuid,text) to authenticated;

commit;
