-- Self-service password reset.
--
-- A student asks from the sign-in screen and the link goes to the email on
-- their account. The committee no longer approves anything; its page becomes a
-- read-only history of what was asked and what was sent.
--
-- Three things this schema has to support, all decided deliberately:
--   1. The response is identical whether or not the address matches a student,
--      so the form cannot be used to find out who is in the promotion.
--   2. Repeats are limited per address, per network address and globally per
--      day, so nobody can flood an inbox or burn the mailbox quota.
--   3. Only hashes of the address and the network address are kept, so the
--      limit ledger is not a second copy of the student list.

begin;

alter table public.student_password_reset_requests
  add column if not exists outcome text,
  add column if not exists source text,
  add column if not exists email_hash text,
  add column if not exists ip_hash text,
  add column if not exists token_hash text,
  add column if not exists sent_at timestamptz,
  add column if not exists redeemed_at timestamptz;

alter table public.student_password_reset_requests
  drop constraint if exists student_password_reset_requests_status_check;
alter table public.student_password_reset_requests
  add constraint student_password_reset_requests_status_check
  check (status in ('pending','approved','sent','no_match','failed','redeemed'));

alter table public.student_password_reset_requests
  drop constraint if exists student_password_reset_requests_review_state_check;
alter table public.student_password_reset_requests
  add constraint student_password_reset_requests_review_state_check check (
    (status='pending' and reviewed_by is null and reviewed_at is null
      and resolved_student_id is null and reset_link_generated_at is null)
    or
    (status='approved' and reviewed_by is not null and reviewed_at is not null
      and resolved_student_id is not null)
    or
    (status in ('sent','no_match','failed','redeemed'))
  );

create index if not exists student_password_reset_requests_history_idx
  on public.student_password_reset_requests (requested_at desc);

create table if not exists public.password_reset_email_attempts (
  id bigserial primary key,
  email_hash text not null,
  ip_hash text,
  created_at timestamptz not null default clock_timestamp(),
  sent boolean not null default false,
  outcome text
);

create index if not exists password_reset_attempts_email_time_idx
  on public.password_reset_email_attempts (email_hash, created_at desc);
create index if not exists password_reset_attempts_ip_time_idx
  on public.password_reset_email_attempts (ip_hash, created_at desc);
create index if not exists password_reset_attempts_time_idx
  on public.password_reset_email_attempts (created_at desc);

alter table public.password_reset_email_attempts enable row level security;
revoke all on table public.password_reset_email_attempts from public, anon, authenticated;

-- Decides whether this attempt may send, and records the attempt.
-- Called only by the reset function with the service role.
create or replace function public.begin_password_reset_attempt(
  p_email_hash text,
  p_ip_hash text
)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_id bigint;
  v_recent integer;
  v_hourly integer;
  v_ip_hourly integer;
  v_daily integer;
begin
  if p_email_hash is null or length(btrim(p_email_hash))<16 then
    raise exception 'An email hash is required';
  end if;

  select count(*) into v_recent
  from public.password_reset_email_attempts
  where email_hash=p_email_hash and created_at > clock_timestamp() - interval '60 seconds';

  select count(*) into v_hourly
  from public.password_reset_email_attempts
  where email_hash=p_email_hash and created_at > clock_timestamp() - interval '1 hour';

  select count(*) into v_ip_hourly
  from public.password_reset_email_attempts
  where p_ip_hash is not null and ip_hash=p_ip_hash and created_at > clock_timestamp() - interval '1 hour';

  select count(*) into v_daily
  from public.password_reset_email_attempts
  where sent and created_at > clock_timestamp() - interval '24 hours';

  if v_recent>=1 or v_hourly>=3 or v_ip_hourly>=10 or v_daily>=200 then
    return jsonb_build_object('allowed',false,'attempt_id',null,
      'reason',case when v_recent>=1 then 'address_wait'
                    when v_hourly>=3 then 'address_hourly'
                    when v_ip_hourly>=10 then 'network_hourly'
                    else 'daily_ceiling' end);
  end if;

  insert into public.password_reset_email_attempts(email_hash,ip_hash)
  values(p_email_hash,p_ip_hash)
  returning id into v_id;

  return jsonb_build_object('allowed',true,'attempt_id',v_id,'reason',null);
end
$function$;

create or replace function public.finish_password_reset_attempt(
  p_attempt_id bigint,
  p_sent boolean,
  p_outcome text
)
returns void
language plpgsql
security definer
set search_path=''
as $function$
begin
  update public.password_reset_email_attempts
  set sent=coalesce(p_sent,false), outcome=p_outcome
  where id=p_attempt_id;
end
$function$;

-- Called by the portal the moment a student finishes setting a new password
-- from a link. Knowing the token is the only requirement, so it cannot be used
-- to mark anyone else's link.
create or replace function public.mark_password_reset_redeemed(p_token_hash text)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_id uuid;
begin
  if p_token_hash is null or length(btrim(p_token_hash))<16 then
    return jsonb_build_object('updated',false);
  end if;

  update public.student_password_reset_requests
  set status='redeemed', redeemed_at=clock_timestamp()
  where token_hash=btrim(p_token_hash)
    and redeemed_at is null
  returning id into v_id;

  return jsonb_build_object('updated',v_id is not null);
end
$function$;

revoke all on function public.begin_password_reset_attempt(text,text) from public, anon, authenticated;
revoke all on function public.finish_password_reset_attempt(bigint,boolean,text) from public, anon, authenticated;
-- The reset function runs with the service role, which needs its own grant: revoking from
-- public removes the default grant that the service role would otherwise inherit.
grant execute on function public.begin_password_reset_attempt(text,text) to service_role;
grant execute on function public.finish_password_reset_attempt(bigint,boolean,text) to service_role;
-- The reset function also writes the history row itself, so it needs insert on that table.
grant insert on table public.student_password_reset_requests to service_role;
revoke all on function public.mark_password_reset_redeemed(text) from public;
grant execute on function public.mark_password_reset_redeemed(text) to anon, authenticated;

commit;
