-- 20261230192500_settings_readable_by_students_only_where_needed.sql
--
-- Defect: settings_read_authenticated lets every signed-in account read every
-- row of public.settings: the grace date, the late-fee switch, the
-- over-package-fee override, the maintenance flag and the reset cooldowns. A
-- student can read when fees start and what the committee has configured.
--
-- This migration keeps committee and super admin access exactly as it is and
-- narrows the student branch to the keys the student page actually reads:
--   student_portal_maintenance    the maintenance banner and the portal gate
--   global_deadline_extension_date the deadline shown on the student's page
--   instapay_payment_url          the payment link
--   instapay_qr_path              the QR image path
--   currency                      amount labels
--   package_fee_minor             the package total shown against the rounds
-- Any other key returns no row to a student.
--
-- Callers: the frontend only. Every student-page settings read is one of those
-- six keys; the admin settings page reads the table under a committee or super
-- admin role, which is unchanged.
--
-- Existing data: nothing is rewritten.

do $guard$
begin
  if exists (
    select 1 from pg_policies
    where schemaname='public' and tablename='settings'
      and policyname='settings_read_authenticated'
      and coalesce(qual,'') like '%instapay_payment_url%'
  ) then
    raise exception 'settings_read_authenticated is already narrowed: this migration has been applied';
  end if;
end $guard$;

drop policy if exists settings_read_authenticated on public.settings;

create policy settings_read_authenticated on public.settings
  as permissive for select to authenticated
  using (
    current_app_role() in ('committee_member','super_admin')
    or (
      current_app_role()='student'
      and setting_key in (
        'student_portal_maintenance',
        'global_deadline_extension_date',
        'instapay_payment_url',
        'instapay_qr_path',
        'currency',
        'package_fee_minor'
      )
    )
  );
