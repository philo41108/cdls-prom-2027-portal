-- The Mail page reads the portal's own records live: who has been sent an invite,
-- how many times, and whether they have set the account up yet. Nothing is cached
-- in the page, so it stays true months later.
--
-- invite_sent_at / invite_send_count come from the audit log, which both mail
-- functions write on every successful send (student welcome, committee setup).
-- last_sign_in_at comes from the auth record, which the client cannot read, so the
-- page needs this security-definer function rather than a plain select.

create or replace function public.admin_mail_dashboard()
returns table(
  profile_id uuid,
  full_name text,
  role text,
  email text,
  is_active boolean,
  student_id uuid,
  student_number text,
  invite_sent_at timestamptz,
  invite_send_count bigint,
  must_change_password boolean,
  last_sign_in_at timestamptz,
  reset_sent_at timestamptz,
  reset_send_count bigint
)
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if not exists (
    select 1 from public.profiles me
    where me.id = auth.uid() and me.is_active and me.role = 'super_admin'
  ) and not public.has_permission('manage_committee_accounts') then
    raise exception 'You do not have access to the mail page.';
  end if;

  return query
    select p.id,
           p.full_name,
           p.role::text,
           p.email,
           p.is_active,
           s.id,
           s.student_number,
           inv.sent_at,
           coalesce(inv.sends, 0)::bigint,
           coalesce(p.must_change_password, false),
           u.last_sign_in_at,
           rst.sent_at,
           coalesce(rst.sends, 0)::bigint
    from public.profiles p
    left join public.students s on s.profile_id = p.id
    left join auth.users u on u.id = p.id
    left join lateral (
      select max(a.created_at) as sent_at, count(*) as sends
      from public.audit_logs a
      where a.entity_type = 'profile'
        and a.entity_id::text = p.id::text
        and a.action_key in ('student_welcome_email_sent', 'account_setup_link_generated')
    ) inv on true
    left join lateral (
      select max(a.created_at) as sent_at, count(*) as sends
      from public.audit_logs a
      where a.entity_type = 'profile'
        and a.entity_id::text = p.id::text
        and a.action_key = 'password_reset_email_sent'
    ) rst on true
    order by p.full_name nulls last, p.email;
end
$function$;

revoke all on function public.admin_mail_dashboard() from public, anon;
grant execute on function public.admin_mail_dashboard() to authenticated;
