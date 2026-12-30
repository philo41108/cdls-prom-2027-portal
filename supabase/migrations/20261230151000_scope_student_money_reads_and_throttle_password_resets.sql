-- 20261230151000_scope_student_money_reads_and_throttle_password_resets.sql
--
-- Defect: three functions ran for any logged-in user with no check.
--   * public.obligation_outstanding_minor(uuid) is SECURITY DEFINER and granted
--     to authenticated, so any signed-in student could pass another student's
--     obligation id and read that student's outstanding balance.
--   * public.student_available_credit() had no check on who is asking.
--   * public.submit_student_password_reset_request(...) (and its by-email twin)
--     are granted to anon and could be fired at any identifier without limit,
--     filling student_password_reset_requests with unbounded rows.
--
-- What this migration does:
--   1. obligation_outstanding_minor keeps its exact arithmetic but refuses
--      unless the caller is the student that obligation belongs to, a committee
--      member or super admin, or a trusted server context with no end-user
--      identity (service_role). An unknown or foreign obligation id raises the
--      same Permission denied for a student, so it is not an existence oracle.
--   2. student_available_credit() reads through current_student_id() instead of
--      an implicit profile join. An active student gets their own credit; a
--      staff account or a server context gets 0 as before; a signed-in account
--      that is neither (deactivated, wrong role) is refused instead of silently
--      getting 0.
--   3. Both password reset request RPCs get a per-identifier cooldown, a burst
--      cap and a pending-backlog cap, and supporting indexes.
--
-- Existing data: no row is rewritten. The only behavioural changes are refusals
-- (a student calling another student's obligation id, a non-student calling the
-- credit RPC, a repeated reset request inside the cooldown).

-- ---------------------------------------------------------------------------
-- 1. obligation_outstanding_minor: same arithmetic, scoped
-- ---------------------------------------------------------------------------

create or replace function public.can_compute_obligation_outstanding(p_obligation_id uuid)
returns boolean
language sql
stable security definer
set search_path=''
as $function$
  select
    (select auth.uid()) is null
    or public.current_app_role() in ('committee_member'::public.app_role,'super_admin'::public.app_role)
    or exists(
      select 1 from public.obligations o
      where o.id=p_obligation_id
        and o.student_id=public.current_student_id()
    )
$function$;

revoke all on function public.can_compute_obligation_outstanding(uuid) from public, anon, authenticated;

create or replace function public.obligation_outstanding_minor(p_obligation_id uuid)
returns bigint
language plpgsql
stable security definer
set search_path=''
as $function$
declare
  v_outstanding bigint;
begin
  if not public.can_compute_obligation_outstanding(p_obligation_id) then
    raise exception 'Permission denied' using errcode='42501';
  end if;

  select greatest(
    o.amount_minor
    - coalesce((
        select sum(greatest(
          0,
          w.amount_minor - coalesce((
            select sum(r.amount_minor)
            from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)
        ))
        from public.obligation_waivers w
        where w.obligation_id=o.id
      ),0)
    - coalesce((
        select sum(a.amount_minor)
        from public.payment_allocations a
        where a.obligation_id=o.id
      ),0),
    0
  )::bigint
  into v_outstanding
  from public.obligations o
  where o.id=p_obligation_id;

  return v_outstanding;
end
$function$;

revoke all on function public.obligation_outstanding_minor(uuid) from public, anon;
grant execute on function public.obligation_outstanding_minor(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. student_available_credit: read the caller's own student row only
-- ---------------------------------------------------------------------------

create or replace function public.student_available_credit()
returns bigint
language plpgsql
stable security definer
set search_path=''
as $function$
declare
  v_student_id uuid:=public.current_student_id();
  v_credit bigint;
begin
  if v_student_id is null then
    -- Staff and server contexts have no student row of their own: they get 0,
    -- exactly as this function returned before. A signed-in account that is
    -- neither is refused rather than told 0.
    if (select auth.uid()) is null
       or public.has_permission('view_financial_records') then
      return 0;
    end if;
    raise exception 'Only a student account can read its own available credit' using errcode='42501';
  end if;

  select coalesce(sum(public.payment_unallocated_minor(pay.id)),0)::bigint
    into v_credit
  from public.payments pay
  where pay.student_id=v_student_id
    and pay.status='confirmed';

  return v_credit;
end
$function$;

revoke all on function public.student_available_credit() from public, anon;
grant execute on function public.student_available_credit() to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Password reset requests: cooldown, burst cap, backlog cap
-- ---------------------------------------------------------------------------

create index if not exists student_password_reset_requests_number_recent_idx
  on public.student_password_reset_requests (lower(btrim(student_number)), requested_at desc);
create index if not exists student_password_reset_requests_email_recent_idx
  on public.student_password_reset_requests (lower(btrim(typed_email)), requested_at desc);

create or replace function public.assert_password_reset_rate_limit(p_identifier text, p_kind text)
returns void
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_recent integer;
  v_pending integer;
begin
  -- Per-identifier cooldown: one request per identifier per 10 minutes, whether
  -- the previous one is still pending, was approved or was rejected.
  if p_kind='email' then
    select count(*)::integer into v_recent
    from public.student_password_reset_requests r
    where lower(btrim(r.typed_email))=p_identifier
      and r.requested_at>clock_timestamp()-interval '10 minutes';
  else
    select count(*)::integer into v_recent
    from public.student_password_reset_requests r
    where lower(btrim(r.student_number))=p_identifier
      and r.requested_at>clock_timestamp()-interval '10 minutes';
  end if;

  if v_recent>0 then
    raise exception 'A reset request for this account was sent less than 10 minutes ago. Please wait before sending another.' using errcode='22023';
  end if;

  -- Burst cap: the request form is anonymous, so this is a global ceiling on how
  -- fast the table can grow from anyone at all.
  select count(*)::integer into v_recent
  from public.student_password_reset_requests r
  where r.requested_at>clock_timestamp()-interval '1 minute';
  if v_recent>=20 then
    raise exception 'Too many password reset requests are being sent right now. Please try again in a few minutes.' using errcode='22023';
  end if;

  -- Backlog cap: stop the pending queue growing without bound when the
  -- committee does not clear it.
  select count(*)::integer into v_pending
  from public.student_password_reset_requests r
  where r.status='pending';
  if v_pending>=100 then
    raise exception 'Too many password reset requests are waiting for the committee. Please ask the committee to clear them.' using errcode='22023';
  end if;
end
$function$;

revoke all on function public.assert_password_reset_rate_limit(text,text) from public, anon, authenticated;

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

  insert into public.student_password_reset_requests(student_number,typed_name,requested_at)
  values(p_student_number,p_typed_name,clock_timestamp())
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

  insert into public.student_password_reset_requests(typed_email,typed_name,requested_at)
  values(v_email,p_typed_name,clock_timestamp())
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
