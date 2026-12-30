-- Live baseline of the CDLS Prom 2027 portal database, captured from production
-- (project zthlqzhpuyngzbzjrjxq, PostgreSQL 17.12) on 2026-12-30.
--
-- Purpose: rebuilding from this repository must produce the database that is
-- actually running. The migrations in supabase/migrations/ are a history of
-- patches and do not add up to the live schema; about ten functions exist only
-- in production and several others drifted. This file is the whole live
-- structure in one script: types, tables, constraints, indexes, views,
-- functions, triggers, policies, grants and the reference rows the app needs.
--
-- Apply to an empty Supabase project (schemas auth, storage and the roles
-- anon, authenticated, service_role come from the platform):
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f 20261230160000_live_baseline.sql
--
-- Two notes for a non-Supabase target: pgcrypto's crypt()/gen_random_bytes()
-- are referenced through extensions.*, and the view uses security_invoker
-- (PostgreSQL 15+). Row level security is part of this file, so a rebuild
-- behaves the same for anon, student, committee and service roles.
--
-- Data is deliberately not included beyond reference rows: the live data is
-- simulation and disposable.

set check_function_bodies = false;
set client_min_messages = warning;

create schema if not exists private;
grant usage on schema private to postgres;

-- ---------------------------------------------------------------- extensions
create extension if not exists pg_stat_statements with schema extensions;
create extension if not exists uuid-ossp with schema extensions;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists supabase_vault with schema vault;
create extension if not exists pg_cron with schema pg_catalog;

-- ---------------------------------------------------------------- enum types
create type public.audit_actor_type as enum ('user', 'system');
create type public.proof_status as enum ('pending', 'approved', 'rejected');
create type public.payment_method as enum ('cash', 'bank_transfer', 'instapay', 'other');
create type public.app_role as enum ('student', 'committee_member', 'super_admin');
create type public.obligation_type as enum ('instalment', 'late_fee', 'adjustment');
create type public.payment_status as enum ('confirmed', 'reversal');
create type auth.oauth_authorization_status as enum ('pending', 'approved', 'denied', 'expired');
create type auth.oauth_response_type as enum ('code');
create type auth.oauth_client_type as enum ('public', 'confidential');
create type auth.factor_type as enum ('totp', 'webauthn', 'phone', 'recovery_code');
create type auth.factor_status as enum ('unverified', 'verified');
create type auth.aal_level as enum ('aal1', 'aal2', 'aal3');
create type auth.code_challenge_method as enum ('s256', 'plain');
create type auth.one_time_token_type as enum ('confirmation_token', 'reauthentication_token', 'recovery_token', 'email_change_token_new', 'email_change_token_current', 'phone_change_token');
create type auth.oauth_registration_type as enum ('dynamic', 'manual');
create type storage.buckettype as enum ('STANDARD', 'ANALYTICS', 'VECTOR');
create type realtime.equality_op as enum ('eq', 'neq', 'lt', 'lte', 'gt', 'gte', 'in', 'like', 'ilike', 'is', 'match', 'imatch', 'isdistinct');
create type realtime.action as enum ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'ERROR');

-- ---------------------------------------------------------------- tables
create table public.profiles (
  id uuid not null,
  full_name text not null,
  email text,
  role app_role default 'student'::app_role not null,
  is_active boolean default true not null,
  must_change_password boolean default false not null,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null
);
create table public.students (
  id uuid default gen_random_uuid() not null,
  profile_id uuid,
  student_number text,
  package_fee_minor bigint default 850000 not null,
  is_active boolean default true not null,
  notes text,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null
);
create table public.permission_catalog (
  permission_key text not null,
  description text not null,
  is_sensitive boolean default false not null
);
create table public.role_permissions (
  role app_role not null,
  permission_key text not null,
  is_enabled boolean default false not null,
  updated_by uuid,
  updated_at timestamp with time zone default now() not null
);
create table public.user_permission_overrides (
  user_id uuid not null,
  permission_key text not null,
  is_enabled boolean not null,
  updated_by uuid,
  reason text not null,
  updated_at timestamp with time zone default now() not null
);
create table public.obligation_waivers (
  id uuid default gen_random_uuid() not null,
  obligation_id uuid not null,
  amount_minor bigint not null,
  reason text not null,
  created_by uuid,
  created_at timestamp with time zone default now() not null
);
create table public.payments (
  id uuid default gen_random_uuid() not null,
  student_id uuid not null,
  status payment_status default 'confirmed'::payment_status not null,
  amount_minor bigint not null,
  payment_method payment_method default 'other'::payment_method not null,
  payment_reference text,
  payment_date date default ((now() AT TIME ZONE 'Africa/Cairo'::text))::date not null,
  notes text,
  reverses_payment_id uuid,
  recorded_by uuid,
  created_at timestamp with time zone default now() not null
);
create table public.payment_allocations (
  id uuid default gen_random_uuid() not null,
  payment_id uuid not null,
  obligation_id uuid not null,
  amount_minor bigint not null,
  reverses_allocation_id uuid,
  created_at timestamp with time zone default now() not null
);
create table public.settings (
  setting_key text not null,
  setting_value jsonb not null,
  description text,
  updated_by uuid,
  updated_at timestamp with time zone default now() not null
);
create table public.impersonation_sessions (
  id uuid default gen_random_uuid() not null,
  admin_user_id uuid,
  student_id uuid not null,
  started_at timestamp with time zone default now() not null,
  ended_at timestamp with time zone,
  ended_reason text
);
create table public.deposit_rounds (
  id uuid default gen_random_uuid() not null,
  name text not null,
  description text,
  amount_minor bigint not null,
  due_at date not null,
  late_fee_minor bigint default 0 not null,
  sequence_no integer not null,
  is_active boolean default true not null,
  created_by uuid,
  created_at timestamp with time zone default now() not null,
  updated_at timestamp with time zone default now() not null,
  audience_mode text default 'all'::text not null
);
create table public.audit_logs (
  id bigint not null,
  actor_type audit_actor_type default 'user'::audit_actor_type not null,
  actor_user_id uuid,
  impersonated_student_id uuid,
  action_key text not null,
  entity_type text not null,
  entity_id text,
  reason text,
  before_data jsonb,
  after_data jsonb,
  metadata jsonb default '{}'::jsonb not null,
  created_at timestamp with time zone default now() not null,
  actor_name text,
  actor_student_number text,
  impersonated_student_name text,
  impersonated_student_number text
);
create table public.payment_proofs (
  id uuid default gen_random_uuid() not null,
  student_id uuid not null,
  claimed_amount_minor bigint not null,
  storage_bucket text default 'payment-proofs'::text not null,
  storage_path text not null,
  status proof_status default 'pending'::proof_status not null,
  student_note text,
  reviewer_note text,
  reviewed_by uuid,
  reviewed_at timestamp with time zone,
  resulting_payment_id uuid,
  submitted_at timestamp with time zone default now() not null,
  approved_amount_minor bigint
);
create table public.obligation_waiver_reinstatements (
  id uuid default gen_random_uuid() not null,
  waiver_id uuid not null,
  amount_minor bigint not null,
  reason text not null,
  created_by uuid,
  created_at timestamp with time zone default now() not null
);
create table public.obligations (
  id uuid default gen_random_uuid() not null,
  student_id uuid not null,
  deposit_round_id uuid,
  obligation_type obligation_type not null,
  parent_obligation_id uuid,
  description text not null,
  amount_minor bigint not null,
  due_at date not null,
  assessed_at timestamp with time zone default now() not null,
  created_by uuid,
  created_at timestamp with time zone default now() not null
);
create table public.deposit_round_audience_members (
  round_id uuid not null,
  student_id uuid not null,
  created_at timestamp with time zone default now() not null
);
create table public.student_password_reset_requests (
  id uuid default gen_random_uuid() not null,
  student_number text,
  typed_name text not null,
  requested_at timestamp with time zone default clock_timestamp() not null,
  status text default 'pending'::text not null,
  reviewed_by uuid,
  reviewed_at timestamp with time zone,
  resolved_student_id uuid,
  reset_link_generated_at timestamp with time zone,
  typed_email text
);
create table public.payment_refunds (
  id uuid default gen_random_uuid() not null,
  payment_id uuid not null,
  student_id uuid not null,
  amount_minor bigint not null,
  reason text not null,
  recorded_by uuid,
  recorded_by_name text not null,
  created_at timestamp with time zone default now() not null
);

-- ---------------------------------------------------------------- constraints
alter table public.audit_logs add constraint audit_logs_pkey PRIMARY KEY (id);
alter table public.deposit_round_audience_members add constraint deposit_round_audience_members_pkey PRIMARY KEY (round_id, student_id);
alter table public.deposit_rounds add constraint deposit_rounds_pkey PRIMARY KEY (id);
alter table public.impersonation_sessions add constraint impersonation_sessions_pkey PRIMARY KEY (id);
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_pkey PRIMARY KEY (id);
alter table public.obligation_waivers add constraint obligation_waivers_pkey PRIMARY KEY (id);
alter table public.obligations add constraint obligations_pkey PRIMARY KEY (id);
alter table public.payment_allocations add constraint payment_allocations_pkey PRIMARY KEY (id);
alter table public.payment_proofs add constraint payment_proofs_pkey PRIMARY KEY (id);
alter table public.payment_refunds add constraint payment_refunds_pkey PRIMARY KEY (id);
alter table public.payments add constraint payments_pkey PRIMARY KEY (id);
alter table public.permission_catalog add constraint permission_catalog_pkey PRIMARY KEY (permission_key);
alter table public.profiles add constraint profiles_pkey PRIMARY KEY (id);
alter table public.role_permissions add constraint role_permissions_pkey PRIMARY KEY (role, permission_key);
alter table public.settings add constraint settings_pkey PRIMARY KEY (setting_key);
alter table public.student_password_reset_requests add constraint student_password_reset_requests_pkey PRIMARY KEY (id);
alter table public.students add constraint students_pkey PRIMARY KEY (id);
alter table public.user_permission_overrides add constraint user_permission_overrides_pkey PRIMARY KEY (user_id, permission_key);
alter table public.deposit_rounds add constraint deposit_rounds_sequence_no_key UNIQUE (sequence_no);
alter table public.payment_proofs add constraint payment_proofs_resulting_payment_id_key UNIQUE (resulting_payment_id);
alter table public.students add constraint students_profile_id_key UNIQUE (profile_id);
alter table public.students add constraint students_student_number_key UNIQUE (student_number);
alter table public.audit_logs add constraint audit_action_not_blank CHECK ((length(TRIM(BOTH FROM action_key)) > 0));
alter table public.audit_logs add constraint audit_entity_not_blank CHECK ((length(TRIM(BOTH FROM entity_type)) > 0));
alter table public.deposit_rounds add constraint deposit_round_amount_positive CHECK ((amount_minor > 0));
alter table public.deposit_rounds add constraint deposit_round_late_fee_nonnegative CHECK ((late_fee_minor >= 0));
alter table public.deposit_rounds add constraint deposit_round_name_not_blank CHECK ((length(TRIM(BOTH FROM name)) > 0));
alter table public.deposit_rounds add constraint deposit_round_sequence_positive CHECK ((sequence_no > 0));
alter table public.deposit_rounds add constraint deposit_rounds_audience_mode_check CHECK ((audience_mode = ANY (ARRAY['all'::text, 'selected'::text])));
alter table public.impersonation_sessions add constraint impersonation_end_after_start CHECK (((ended_at IS NULL) OR (ended_at >= started_at)));
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_amount_minor_check CHECK ((amount_minor > 0));
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_reason_check CHECK ((length(TRIM(BOTH FROM reason)) > 0));
alter table public.obligation_waivers add constraint waiver_amount_positive CHECK ((amount_minor > 0));
alter table public.obligation_waivers add constraint waiver_reason_not_blank CHECK ((length(TRIM(BOTH FROM reason)) > 0));
alter table public.obligations add constraint instalment_round_required CHECK (((obligation_type <> 'instalment'::obligation_type) OR (deposit_round_id IS NOT NULL)));
alter table public.obligations add constraint late_fee_parent_required CHECK (((obligation_type <> 'late_fee'::obligation_type) OR (parent_obligation_id IS NOT NULL)));
alter table public.obligations add constraint obligation_amount_positive CHECK ((amount_minor > 0));
alter table public.payment_allocations add constraint allocation_nonzero CHECK ((amount_minor <> 0));
alter table public.payment_allocations add constraint allocation_reversal_sign CHECK ((((reverses_allocation_id IS NULL) AND (amount_minor > 0)) OR ((reverses_allocation_id IS NOT NULL) AND (amount_minor < 0))));
alter table public.payment_proofs add constraint proof_claim_positive CHECK ((claimed_amount_minor > 0));
alter table public.payment_proofs add constraint proof_review_fields_consistent CHECK ((((status = 'pending'::proof_status) AND (reviewed_by IS NULL) AND (reviewed_at IS NULL) AND (resulting_payment_id IS NULL)) OR ((status = 'approved'::proof_status) AND (reviewed_by IS NOT NULL) AND (reviewed_at IS NOT NULL) AND (resulting_payment_id IS NOT NULL)) OR ((status = 'rejected'::proof_status) AND (reviewed_by IS NOT NULL) AND (reviewed_at IS NOT NULL) AND (resulting_payment_id IS NULL))));
alter table public.payment_proofs add constraint proof_storage_path_not_blank CHECK ((length(TRIM(BOTH FROM storage_path)) > 0));
alter table public.payment_refunds add constraint payment_refunds_amount_minor_check CHECK ((amount_minor > 0));
alter table public.payment_refunds add constraint payment_refunds_reason_check CHECK ((length(TRIM(BOTH FROM reason)) > 0));
alter table public.payments add constraint payment_nonzero CHECK ((amount_minor <> 0));
alter table public.payments add constraint payment_not_self_reversal CHECK (((reverses_payment_id IS NULL) OR (reverses_payment_id <> id)));
alter table public.payments add constraint payment_sign_matches_status CHECK ((((status = 'confirmed'::payment_status) AND (amount_minor > 0) AND (reverses_payment_id IS NULL)) OR ((status = 'reversal'::payment_status) AND (amount_minor < 0) AND (reverses_payment_id IS NOT NULL))));
alter table public.profiles add constraint profiles_name_not_blank CHECK ((length(TRIM(BOTH FROM full_name)) > 0));
alter table public.role_permissions add constraint role_permissions_committee_only CHECK ((role = 'committee_member'::app_role));
alter table public.student_password_reset_requests add constraint student_password_reset_requests_identifier_check CHECK ((((typed_email IS NOT NULL) AND ((length(btrim(typed_email)) >= 3) AND (length(btrim(typed_email)) <= 254)) AND (POSITION(('@'::text) IN (typed_email)) > 1)) OR ((student_number IS NOT NULL) AND ((length(btrim(student_number)) >= 1) AND (length(btrim(student_number)) <= 64)))));
alter table public.student_password_reset_requests add constraint student_password_reset_requests_review_state_check CHECK ((((status = 'pending'::text) AND (reviewed_by IS NULL) AND (reviewed_at IS NULL) AND (resolved_student_id IS NULL) AND (reset_link_generated_at IS NULL)) OR ((status = 'approved'::text) AND (reviewed_by IS NOT NULL) AND (reviewed_at IS NOT NULL) AND (resolved_student_id IS NOT NULL))));
alter table public.student_password_reset_requests add constraint student_password_reset_requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text])));
alter table public.student_password_reset_requests add constraint student_password_reset_requests_typed_name_check CHECK (((length(btrim(typed_name)) >= 1) AND (length(btrim(typed_name)) <= 160)));
alter table public.students add constraint students_fee_nonnegative CHECK ((package_fee_minor >= 0));
alter table public.user_permission_overrides add constraint permission_override_reason_not_blank CHECK ((length(TRIM(BOTH FROM reason)) > 0));
alter table public.audit_logs add constraint audit_logs_actor_user_id_fkey FOREIGN KEY (actor_user_id) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.audit_logs add constraint audit_logs_impersonated_student_id_fkey FOREIGN KEY (impersonated_student_id) REFERENCES students(id) ON DELETE SET NULL;
alter table public.deposit_round_audience_members add constraint deposit_round_audience_members_round_id_fkey FOREIGN KEY (round_id) REFERENCES deposit_rounds(id) ON DELETE CASCADE;
alter table public.deposit_round_audience_members add constraint deposit_round_audience_members_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE CASCADE;
alter table public.deposit_rounds add constraint deposit_rounds_created_by_fkey FOREIGN KEY (created_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.impersonation_sessions add constraint impersonation_sessions_admin_user_id_fkey FOREIGN KEY (admin_user_id) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.impersonation_sessions add constraint impersonation_sessions_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE RESTRICT;
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_created_by_fkey FOREIGN KEY (created_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_waiver_id_fkey FOREIGN KEY (waiver_id) REFERENCES obligation_waivers(id) ON DELETE RESTRICT;
alter table public.obligation_waivers add constraint obligation_waivers_created_by_fkey FOREIGN KEY (created_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.obligation_waivers add constraint obligation_waivers_obligation_id_fkey FOREIGN KEY (obligation_id) REFERENCES obligations(id) ON DELETE RESTRICT;
alter table public.obligations add constraint obligations_created_by_fkey FOREIGN KEY (created_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.obligations add constraint obligations_deposit_round_id_fkey FOREIGN KEY (deposit_round_id) REFERENCES deposit_rounds(id) ON DELETE RESTRICT;
alter table public.obligations add constraint obligations_parent_obligation_id_fkey FOREIGN KEY (parent_obligation_id) REFERENCES obligations(id) ON DELETE RESTRICT;
alter table public.obligations add constraint obligations_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE RESTRICT;
alter table public.payment_allocations add constraint payment_allocations_obligation_id_fkey FOREIGN KEY (obligation_id) REFERENCES obligations(id) ON DELETE RESTRICT;
alter table public.payment_allocations add constraint payment_allocations_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES payments(id) ON DELETE RESTRICT;
alter table public.payment_allocations add constraint payment_allocations_reverses_allocation_id_fkey FOREIGN KEY (reverses_allocation_id) REFERENCES payment_allocations(id) ON DELETE RESTRICT;
alter table public.payment_proofs add constraint payment_proofs_resulting_payment_id_fkey FOREIGN KEY (resulting_payment_id) REFERENCES payments(id) ON DELETE RESTRICT;
alter table public.payment_proofs add constraint payment_proofs_reviewed_by_fkey FOREIGN KEY (reviewed_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.payment_proofs add constraint payment_proofs_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE RESTRICT;
alter table public.payment_refunds add constraint payment_refunds_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES payments(id) ON DELETE CASCADE;
alter table public.payment_refunds add constraint payment_refunds_recorded_by_fkey FOREIGN KEY (recorded_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.payment_refunds add constraint payment_refunds_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE CASCADE;
alter table public.payments add constraint payments_recorded_by_fkey FOREIGN KEY (recorded_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.payments add constraint payments_reverses_payment_id_fkey FOREIGN KEY (reverses_payment_id) REFERENCES payments(id) ON DELETE RESTRICT;
alter table public.payments add constraint payments_student_id_fkey FOREIGN KEY (student_id) REFERENCES students(id) ON DELETE RESTRICT;
alter table public.profiles add constraint profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;
alter table public.role_permissions add constraint role_permissions_permission_key_fkey FOREIGN KEY (permission_key) REFERENCES permission_catalog(permission_key);
alter table public.role_permissions add constraint role_permissions_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.settings add constraint settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.students add constraint students_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES profiles(id) ON DELETE RESTRICT;
alter table public.user_permission_overrides add constraint user_permission_overrides_permission_key_fkey FOREIGN KEY (permission_key) REFERENCES permission_catalog(permission_key);
alter table public.user_permission_overrides add constraint user_permission_overrides_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES profiles(id) ON DELETE SET NULL;
alter table public.user_permission_overrides add constraint user_permission_overrides_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;

-- ---------------------------------------------------------------- indexes
CREATE UNIQUE INDEX profiles_pkey ON public.profiles USING btree (id);
CREATE UNIQUE INDEX profiles_email_lower_uq ON public.profiles USING btree (lower(email)) WHERE (email IS NOT NULL);
CREATE UNIQUE INDEX students_pkey ON public.students USING btree (id);
CREATE UNIQUE INDEX students_profile_id_key ON public.students USING btree (profile_id);
CREATE UNIQUE INDEX students_student_number_key ON public.students USING btree (student_number);
CREATE UNIQUE INDEX permission_catalog_pkey ON public.permission_catalog USING btree (permission_key);
CREATE UNIQUE INDEX role_permissions_pkey ON public.role_permissions USING btree (role, permission_key);
CREATE UNIQUE INDEX user_permission_overrides_pkey ON public.user_permission_overrides USING btree (user_id, permission_key);
CREATE UNIQUE INDEX obligation_waivers_pkey ON public.obligation_waivers USING btree (id);
CREATE INDEX obligation_waivers_obligation_idx ON public.obligation_waivers USING btree (obligation_id);
CREATE UNIQUE INDEX payments_pkey ON public.payments USING btree (id);
CREATE UNIQUE INDEX one_reversal_per_payment ON public.payments USING btree (reverses_payment_id) WHERE (reverses_payment_id IS NOT NULL);
CREATE INDEX payments_student_date_idx ON public.payments USING btree (student_id, payment_date DESC, created_at DESC);
CREATE UNIQUE INDEX payment_allocations_pkey ON public.payment_allocations USING btree (id);
CREATE UNIQUE INDEX one_reversal_per_allocation ON public.payment_allocations USING btree (reverses_allocation_id) WHERE (reverses_allocation_id IS NOT NULL);
CREATE INDEX payment_allocations_obligation_idx ON public.payment_allocations USING btree (obligation_id);
CREATE INDEX payment_allocations_payment_idx ON public.payment_allocations USING btree (payment_id);
CREATE UNIQUE INDEX settings_pkey ON public.settings USING btree (setting_key);
CREATE UNIQUE INDEX impersonation_sessions_pkey ON public.impersonation_sessions USING btree (id);
CREATE UNIQUE INDEX one_open_impersonation_per_admin ON public.impersonation_sessions USING btree (admin_user_id) WHERE (ended_at IS NULL);
CREATE UNIQUE INDEX deposit_rounds_pkey ON public.deposit_rounds USING btree (id);
CREATE UNIQUE INDEX deposit_rounds_sequence_no_key ON public.deposit_rounds USING btree (sequence_no);
CREATE UNIQUE INDEX audit_logs_pkey ON public.audit_logs USING btree (id);
CREATE INDEX audit_logs_created_at_idx ON public.audit_logs USING btree (created_at DESC);
CREATE INDEX audit_logs_actor_idx ON public.audit_logs USING btree (actor_user_id, created_at DESC);
CREATE INDEX audit_logs_entity_idx ON public.audit_logs USING btree (entity_type, entity_id);
CREATE UNIQUE INDEX payment_proofs_pkey ON public.payment_proofs USING btree (id);
CREATE UNIQUE INDEX payment_proofs_resulting_payment_id_key ON public.payment_proofs USING btree (resulting_payment_id);
CREATE INDEX payment_proofs_student_submitted_idx ON public.payment_proofs USING btree (student_id, submitted_at DESC);
CREATE INDEX payment_proofs_pending_idx ON public.payment_proofs USING btree (submitted_at) WHERE (status = 'pending'::proof_status);
CREATE UNIQUE INDEX obligation_waiver_reinstatements_pkey ON public.obligation_waiver_reinstatements USING btree (id);
CREATE INDEX waiver_reinstatements_waiver_idx ON public.obligation_waiver_reinstatements USING btree (waiver_id);
CREATE UNIQUE INDEX obligations_pkey ON public.obligations USING btree (id);
CREATE UNIQUE INDEX one_student_obligation_per_round ON public.obligations USING btree (student_id, deposit_round_id) WHERE (obligation_type = 'instalment'::obligation_type);
CREATE UNIQUE INDEX one_late_fee_per_parent ON public.obligations USING btree (parent_obligation_id) WHERE (obligation_type = 'late_fee'::obligation_type);
CREATE INDEX obligations_student_due_idx ON public.obligations USING btree (student_id, due_at, created_at);
CREATE UNIQUE INDEX obligations_one_late_fee_per_parent ON public.obligations USING btree (parent_obligation_id) WHERE (obligation_type = 'late_fee'::obligation_type);
CREATE UNIQUE INDEX deposit_round_audience_members_pkey ON public.deposit_round_audience_members USING btree (round_id, student_id);
CREATE INDEX deposit_round_audience_members_student_idx ON public.deposit_round_audience_members USING btree (student_id, round_id);
CREATE UNIQUE INDEX student_password_reset_requests_pkey ON public.student_password_reset_requests USING btree (id);
CREATE UNIQUE INDEX student_password_reset_requests_one_open_per_student_idx ON public.student_password_reset_requests USING btree (lower(btrim(student_number))) WHERE (status = 'pending'::text);
CREATE INDEX student_password_reset_requests_pending_time_idx ON public.student_password_reset_requests USING btree (requested_at) WHERE (status = 'pending'::text);
CREATE UNIQUE INDEX student_password_reset_requests_one_open_per_email_idx ON public.student_password_reset_requests USING btree (lower(btrim(typed_email))) WHERE (status = 'pending'::text);
CREATE UNIQUE INDEX payment_refunds_pkey ON public.payment_refunds USING btree (id);
CREATE INDEX payment_refunds_student_created_idx ON public.payment_refunds USING btree (student_id, created_at DESC);
CREATE INDEX payment_refunds_payment_idx ON public.payment_refunds USING btree (payment_id);
-- ---------------------------------------------------------------- functions
CREATE OR REPLACE FUNCTION private.reconcile_student_late_fees(p_student_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_parent record;
  v_fee record;
  v_w record;
  v_rel record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid := auth.uid();
  v_credit_released boolean := false;
  v_outstanding bigint;
  v_remaining bigint;
  v_offset_reason constant text := 'Automatic: instalment no longer overdue';
  v_reinstate_reason constant text := 'Automatic: instalment overdue again';
begin
  if p_student_id is null then
    raise exception 'Student id is required';
  end if;

  select nullif(setting_value #>> '{}','null')::date
    into v_grace
  from public.settings
  where setting_key='global_deadline_extension_date';

  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text,20261229));

  for v_parent in
    select o.* from public.obligations o
    where o.student_id=p_student_id and o.obligation_type='instalment'
    order by o.id for update
  loop
    select coalesce(dr.late_fee_minor,0) into v_fee_minor
    from public.deposit_rounds dr where dr.id=v_parent.deposit_round_id;

    v_overdue :=
      (v_grace is null or public.cairo_today()>v_grace)
      and public.cairo_today()>v_parent.due_at
      and greatest(
        v_parent.amount_minor
        -coalesce((
          select sum(greatest(0,w.amount_minor-coalesce((
            select sum(r.amount_minor) from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)))
          from public.obligation_waivers w where w.obligation_id=v_parent.id
        ),0)
        -coalesce((
          select sum(a.amount_minor+coalesce((select sum(ra.amount_minor) from public.payment_allocations ra where ra.reverses_allocation_id=a.id),0))
          from public.payment_allocations a join public.payments p on p.id=a.payment_id
          where a.obligation_id=v_parent.id
            and p.status::text='confirmed'
            and p.payment_date<=v_parent.due_at
        ),0),
        0
      )>0
      and coalesce(v_fee_minor,0)>0;

    if v_overdue and not exists (
      select 1
      from public.audit_logs al
      where al.action_key='obligation_removed'
        and coalesce(al.metadata->'removed_late_fee_parent_ids','[]'::jsonb) ? v_parent.id::text
    ) then
      select o.id into v_fee from public.obligations o
      where o.student_id=p_student_id and o.obligation_type='late_fee'
        and o.parent_obligation_id=v_parent.id
      order by o.created_at,o.id limit 1 for update;

      if v_fee.id is null then
        insert into public.obligations(
          student_id,deposit_round_id,obligation_type,parent_obligation_id,
          description,amount_minor,due_at,assessed_at,created_by
        ) values(
          p_student_id,v_parent.deposit_round_id,'late_fee',v_parent.id,
          'Late fee: '||v_parent.description,v_fee_minor,v_parent.due_at,
          (v_parent.due_at + 1)::timestamp at time zone 'Africa/Cairo',
          v_actor
        ) returning id into v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_assessed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
            'amount_minor',v_fee_minor,'due_at',v_parent.due_at)
        );
      else
        for v_w in
          select w.id, w.amount_minor,
                 coalesce((select sum(r.amount_minor) from public.obligation_waiver_reinstatements r
                           where r.waiver_id=w.id),0) as reinstated_minor
          from public.obligation_waivers w
          where w.obligation_id=v_fee.id and w.reason=v_offset_reason
          order by w.created_at,w.id
          for update
        loop
          v_remaining := v_w.amount_minor - v_w.reinstated_minor;
          if v_remaining > 0 then
            insert into public.obligation_waiver_reinstatements(waiver_id,amount_minor,reason,created_by)
            values(v_w.id,v_remaining,v_reinstate_reason,v_actor);

            v_credit_released := true;

            perform public.write_audit(
              'automatic_late_fee_reinstated','obligation',v_fee.id::text,null,null,
              jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
                'amount_minor',v_remaining)
            );
          end if;
        end loop;
      end if;
    else
      for v_fee in
        select o.id from public.obligations o
        where o.student_id=p_student_id and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.id for update
      loop
        for v_rel in
          select a.id, a.payment_id, a.obligation_id,
                 a.amount_minor+coalesce((select sum(ra.amount_minor)
                   from public.payment_allocations ra
                   where ra.reverses_allocation_id=a.id),0) as net_amount
          from public.payment_allocations a
          where a.obligation_id=v_fee.id
            and a.reverses_allocation_id is null
          order by a.created_at,a.id
          for update
        loop
          if v_rel.net_amount > 0 then
            insert into public.payment_allocations(
              payment_id,obligation_id,amount_minor,reverses_allocation_id
            ) values(
              v_rel.payment_id,v_rel.obligation_id,-v_rel.net_amount,v_rel.id
            );
            v_credit_released := true;
          end if;
        end loop;

        v_outstanding := public.obligation_outstanding_minor(v_fee.id);
        if v_outstanding > 0 then
          insert into public.obligation_waivers(obligation_id,amount_minor,reason,created_by)
          values(v_fee.id,v_outstanding,v_offset_reason,v_actor);

          perform public.write_audit(
            'automatic_late_fee_suspended','obligation',v_fee.id::text,null,null,
            jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
              'amount_minor',v_outstanding)
          );
        end if;
      end loop;
    end if;
  end loop;

  if v_credit_released then
    perform public.allocate_student_credit_oldest_first_internal(p_student_id);
  end if;
end
$function$;

CREATE OR REPLACE FUNCTION private.remove_round_audience_member_on_obligation_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if old.obligation_type='instalment' and old.deposit_round_id is not null then
    delete from public.deposit_round_audience_members
    where round_id=old.deposit_round_id and student_id=old.student_id;
  end if;
  return old;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_add_student_extra_charge(p_student_id uuid, p_description text, p_amount_minor bigint, p_due_at date, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('record_payments');
  v_obligation uuid;
begin
  if p_student_id is null
     or p_description is null or length(trim(p_description))=0
     or p_amount_minor is null or p_amount_minor<=0
     or p_due_at is null
     or p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Student, description, positive amount, due date and reason are required';
  end if;

  perform 1 from public.students where id=p_student_id and is_active for update;
  if not found then raise exception 'Active student not found'; end if;

  insert into public.obligations(
    student_id,deposit_round_id,obligation_type,parent_obligation_id,
    description,amount_minor,due_at,created_by
  )
  values(
    p_student_id,null,'adjustment',null,trim(p_description),p_amount_minor,p_due_at,v_actor
  )
  returning id into v_obligation;

  perform public.write_audit(
    'student_extra_charge_created','obligation',v_obligation::text,
    null,null,
    jsonb_build_object(
      'student_id',p_student_id,'description',trim(p_description),
      'amount_minor',p_amount_minor,'due_at',p_due_at,'reason',trim(p_reason)
    )
  );

  return v_obligation;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_begin_committee_account_deletion(p_user_id uuid, p_confirm_name text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('delete_committee_accounts');
 v_target public.profiles%rowtype;
 v_admin_count integer;
 v_audit_id bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended('committee-account-deletion',0));
 if p_user_id is null or p_user_id=v_actor then
   raise exception 'You cannot delete the account currently signed in';
 end if;
 if nullif(trim(coalesce(p_reason,'')),'') is null then
   raise exception 'A deletion reason is required';
 end if;
 select * into v_target from public.profiles where id=p_user_id for update;
 if not found then raise exception 'Committee account not found'; end if;
 if v_target.role not in ('committee_member'::public.app_role,'super_admin'::public.app_role) then
   raise exception 'Only committee accounts can be deleted here';
 end if;
 if v_target.full_name is distinct from coalesce(p_confirm_name,'') then
   raise exception 'Typed name does not match';
 end if;
 if not v_target.is_active then raise exception 'Committee account is already inactive'; end if;
 if v_target.role='super_admin'::public.app_role then
   select count(*) into v_admin_count from public.profiles
   where role='super_admin'::public.app_role and is_active;
   if v_admin_count<=1 then raise exception 'Cannot delete the last active administrator'; end if;
 end if;
 update public.profiles set is_active=false,updated_at=now() where id=p_user_id;
 v_audit_id:=public.write_audit(
  'committee_account_deletion_started','committee_account',p_user_id::text,
  trim(p_reason),
  jsonb_build_object('id',v_target.id,'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role,'is_active',true),
  jsonb_build_object('profile_inactive',true,'auth_deletion_pending',true,'profile_retained',true)
 );
 return jsonb_build_object('success',true,'audit_id',v_audit_id,'auth_user_id',p_user_id,
  'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_begin_student_deletion(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

CREATE OR REPLACE FUNCTION public.admin_delete_deposit_round(p_round_id uuid, p_reason text DEFAULT 'Deposit round deleted'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('delete_deposit_rounds');
  v_round public.deposit_rounds%rowtype;
  v_obligation_ids uuid[];
  v_student_ids uuid[];
  v_allocation_total bigint:=0;
  v_allocation_count integer:=0;
  v_before jsonb;
  v_student_id uuid;
begin
  if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  select * into v_round from public.deposit_rounds where id=p_round_id for update;
  if not found then raise exception 'Deposit round not found'; end if;

  -- Materialize any due late fees before collecting the round's obligations.
  for v_student_id in
    select distinct student_id from public.obligations
    where deposit_round_id=p_round_id order by student_id
  loop
    perform * from public.get_student_money_ledger(v_student_id);
  end loop;

  select coalesce(array_agg(id),'{}'::uuid[]),
         coalesce(array_agg(distinct student_id),'{}'::uuid[])
    into v_obligation_ids,v_student_ids
  from public.obligations where deposit_round_id=p_round_id;

  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_student_ids) x order by x;
  perform 1 from public.obligations where id=any(v_obligation_ids)
  order by student_id,id for update;

  select coalesce(sum(a.amount_minor),0),count(*) into v_allocation_total,v_allocation_count
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids)
     or a.reverses_allocation_id in (
       select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
     );

  v_before:=jsonb_build_object('round',to_jsonb(v_round),'obligation_ids',to_jsonb(v_obligation_ids),
    'student_ids',to_jsonb(v_student_ids),'allocation_rows',v_allocation_count,
    'allocation_net_minor',v_allocation_total);

  -- Reversal allocation rows first because reverses_allocation_id is RESTRICT.
  delete from public.payment_allocations a
  where a.reverses_allocation_id in (
    select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
  ) or (a.obligation_id=any(v_obligation_ids) and a.reverses_allocation_id is not null);

  delete from public.payment_allocations where obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (select w.id from public.obligation_waivers w where w.obligation_id=any(v_obligation_ids));
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  -- Late fees are children of instalments, so delete children first.
  delete from public.obligations where id=any(v_obligation_ids) and obligation_type='late_fee';
  delete from public.obligations where id=any(v_obligation_ids);
  delete from public.deposit_rounds where id=p_round_id;

  perform public.write_audit('deposit_round_deleted','deposit_round',p_round_id::text,trim(p_reason),
    v_before,jsonb_build_object('deleted',true,'obligation_count',cardinality(v_obligation_ids),
      'allocation_rows_removed',v_allocation_count,
      'allocation_net_minor_returned_to_credit',v_allocation_total,
      'payments_changed',false,'statement_cash_lines_changed',false));

  for v_student_id in select unnest(v_student_ids) order by 1 loop
    perform private.reconcile_student_late_fees(v_student_id); perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  return jsonb_build_object('success',true,'round_id',p_round_id,
    'obligation_count',cardinality(v_obligation_ids),'allocation_rows_removed',v_allocation_count,
    'allocation_net_minor_returned_to_credit',v_allocation_total,'payments_changed',false);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_delete_unused_account(p_user_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid := public.require_super_admin();
 v_profile public.profiles%rowtype;
 v_student_id uuid;
begin
 if p_user_id is null or p_user_id=v_actor then
   raise exception 'Select another account; you cannot delete your own account';
 end if;
 if p_reason is null or length(trim(p_reason))=0 then
   raise exception 'A deletion reason is required';
 end if;

 select * into v_profile
 from public.profiles
 where id=p_user_id
 for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role='super_admin' then
   raise exception 'Super Admin accounts cannot be deleted from this screen';
 end if;

 select id into v_student_id
 from public.students
 where profile_id=p_user_id
 for update;

 if v_student_id is not null and (
   exists(select 1 from public.payments where student_id=v_student_id)
   or exists(select 1 from public.obligations where student_id=v_student_id)
   or exists(select 1 from public.payment_proofs where student_id=v_student_id)
   or exists(select 1 from public.impersonation_sessions where student_id=v_student_id)
   or exists(select 1 from public.audit_logs where impersonated_student_id=v_student_id)
 ) then
   raise exception 'This student has financial, proof, impersonation, or audit history. Deactivate the account instead; records are retained.';
 end if;

 if exists(select 1 from public.audit_logs where actor_user_id=p_user_id)
    or exists(select 1 from public.deposit_rounds where created_by=p_user_id)
    or exists(select 1 from public.impersonation_sessions where admin_user_id=p_user_id)
    or exists(select 1 from public.obligations where created_by=p_user_id)
    or exists(select 1 from public.obligation_waivers where created_by=p_user_id)
    or exists(select 1 from public.obligation_waiver_reinstatements where created_by=p_user_id)
    or exists(select 1 from public.payments where recorded_by=p_user_id)
    or exists(select 1 from public.payment_proofs where reviewed_by=p_user_id)
    or exists(select 1 from public.role_permissions where updated_by=p_user_id)
    or exists(select 1 from public.settings where updated_by=p_user_id)
    or exists(select 1 from public.user_permission_overrides where updated_by=p_user_id) then
   raise exception 'This account is referenced by retained audit or financial records. Deactivate the account instead; records are retained.';
 end if;

 perform public.write_audit(
   'account_deleted','profile',p_user_id::text,trim(p_reason),
   jsonb_build_object('full_name',v_profile.full_name,'email',v_profile.email,'role',v_profile.role),
   jsonb_build_object('deleted',true),null,null
 );

 if v_student_id is not null then
   delete from public.students where id=v_student_id;
 end if;
 delete from public.profiles where id=p_user_id;
 delete from auth.users where id=p_user_id;
 if not found then raise exception 'Auth account was not found during deletion'; end if;

 return jsonb_build_object('deleted',true,'user_id',p_user_id,'role',v_profile.role);
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_export_financial_data()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('export_financial_data');
 v_result jsonb;
begin
 if public.has_permission('view_financial_records') then
   perform count(*) from public.get_student_money_ledger(null);
 end if;

 select jsonb_build_object(
  'students',(select coalesce(jsonb_agg(jsonb_build_object(
    'student_id',s.id,'student_number',s.student_number,'name',p.full_name,'email',p.email,
    'account_active',p.is_active,'student_active',s.is_active,'package_fee_minor',s.package_fee_minor
  )),'[]'::jsonb) from public.students s left join public.profiles p on p.id=s.profile_id),

  'student_totals',(select coalesce(jsonb_agg(jsonb_build_object(
    'student_id',s.id,'student_number',s.student_number,'name',p.full_name,
    'package_fee_minor',s.package_fee_minor,
    'total_obligations_minor',coalesce(ob.total_obligations_minor,0),
    'net_paid_minor',coalesce(pay.net_paid_minor,0),'net_collected_minor',coalesce(pay.net_paid_minor,0),
    'net_allocated_minor',coalesce(al.net_allocated_minor,0),
    'outstanding_minor',coalesce(ob.outstanding_minor,0),
    'available_credit_minor',coalesce(pay.available_credit_minor,0)
  ) order by p.full_name,s.student_number),'[]'::jsonb)
  from public.students s
  left join public.profiles p on p.id=s.profile_id
  left join lateral (
    select
      sum(o.amount_minor-coalesce(w.net_waived_minor,0))::bigint as total_obligations_minor,
      sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    left join lateral (
      select sum(greatest(0,x.amount_minor-coalesce((
        select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id
      ),0)))::bigint as net_waived_minor
      from public.obligation_waivers x where x.obligation_id=o.id
    ) w on true
    where o.student_id=s.id
  ) ob on true
  left join lateral (
    select
      (coalesce(sum(pay.amount_minor) filter(where pay.status::text in ('confirmed','reversal')),0)-coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0))::bigint as net_paid_minor,
      coalesce(sum(public.payment_unallocated_minor(pay.id)) filter(where pay.status='confirmed'),0)::bigint as available_credit_minor
    from public.payments pay where pay.student_id=s.id
  ) pay on true
  left join lateral (
    select coalesce(sum(a.amount_minor),0)::bigint as net_allocated_minor
    from public.payment_allocations a join public.obligations o on o.id=a.obligation_id
    where o.student_id=s.id
  ) al on true),

  'obligation_financials',(select coalesce(jsonb_agg(jsonb_build_object(
    'obligation',to_jsonb(o),
    'net_waived_minor',coalesce(w.net_waived_minor,0),
    'allocated_minor',coalesce(a.allocated_minor,0),
    'outstanding_minor',public.obligation_outstanding_minor(o.id)
  ) order by o.student_id,o.due_at,o.created_at),'[]'::jsonb)
  from public.obligations o
  left join lateral (
    select sum(greatest(0,x.amount_minor-coalesce((
      select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id
    ),0)))::bigint as net_waived_minor
    from public.obligation_waivers x where x.obligation_id=o.id
  ) w on true
  left join lateral (
    select sum(a.amount_minor)::bigint as allocated_minor
    from public.payment_allocations a where a.obligation_id=o.id
  ) a on true),

  'rounds',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.deposit_rounds r),
  'obligations',(select coalesce(jsonb_agg(to_jsonb(o)),'[]'::jsonb) from public.obligations o),
  'payments',(select coalesce(jsonb_agg(to_jsonb(p)),'[]'::jsonb) from public.payments p),
  'allocations',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.payment_allocations a),
  'waivers',(select coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) from public.obligation_waivers w),
  'waiver_reinstatements',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.obligation_waiver_reinstatements r),
  'proofs',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',pr.id,'student_id',pr.student_id,'resulting_payment_id',pr.resulting_payment_id,
    'submitted_at',pr.submitted_at,'claimed_amount_minor',pr.claimed_amount_minor,
    'status',pr.status,'reviewer_note',pr.reviewer_note,'reviewed_by',pr.reviewed_by,
    'reviewed_at',pr.reviewed_at,'storage_bucket',pr.storage_bucket,'storage_path',pr.storage_path
  )),'[]'::jsonb) from public.payment_proofs pr),
  'refunds',(select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at),'[]'::jsonb) from public.payment_refunds r),
  'money_totals',(select jsonb_build_object(
     'money_in_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.status::text in ('confirmed','reversal')),0),
     'money_out_minor',coalesce((select sum(r.amount_minor) from public.payment_refunds r),0),
     'net_collected_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.status::text in ('confirmed','reversal')),0)-coalesce((select sum(r.amount_minor) from public.payment_refunds r),0)
   )),
  'audit_logs',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.audit_logs a)
 ) into v_result;
 return v_result;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_export_recorder_names()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('view_reports');
 v_names jsonb;
begin
 select coalesce(jsonb_object_agg(p.id::text,p.full_name),'{}'::jsonb)
 into v_names
 from public.profiles p
 where exists (
   select 1
   from public.payments pay
   where pay.recorded_by=p.id
 );
 return v_names;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_get_deposit_round_audience(p_round_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_super_admin();
  v_round public.deposit_rounds%rowtype;
  v_member_ids uuid[];
begin
  select * into v_round from public.deposit_rounds where id=p_round_id;
  if not found then raise exception 'Deposit round not found'; end if;
  select coalesce(array_agg(o.student_id order by o.student_id),'{}'::uuid[])
    into v_member_ids
  from public.obligations o
  where o.deposit_round_id=p_round_id and o.obligation_type='instalment';
  return jsonb_build_object(
    'round_id',p_round_id,
    'audience_mode',v_round.audience_mode,
    'student_ids',to_jsonb(v_member_ids)
  );
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_get_impersonated_student_portal_data()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_student uuid; v_result jsonb;
begin
 perform public.require_super_admin();
 v_student:=public.current_impersonated_student_id();
 if v_student is null then raise exception 'No active student impersonation session'; end if;
 select jsonb_build_object(
 'student',jsonb_build_object('id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,'full_name',p.full_name,'email',p.email),
 'obligations',coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'description',o.description,'obligation_type',o.obligation_type,'amount_minor',o.amount_minor,'due_at',o.due_at,'paid_minor',coalesce((select sum(a.amount_minor) from public.payment_allocations a where a.obligation_id=o.id),0),'waived_minor',coalesce((select sum(w.amount_minor) from public.obligation_waivers w where w.obligation_id=o.id),0),'remaining_minor',public.obligation_outstanding_minor(o.id)) order by o.due_at,o.created_at) from public.obligations o where o.student_id=s.id),'[]'::jsonb),
 'payments',coalesce((select jsonb_agg(jsonb_build_object('id',pay.id,'status',pay.status,'amount_minor',pay.amount_minor,'payment_method',pay.payment_method,'payment_reference',pay.payment_reference,'payment_date',pay.payment_date,'notes',pay.notes,'created_at',pay.created_at) order by pay.payment_date desc,pay.created_at desc) from public.payments pay where pay.student_id=s.id),'[]'::jsonb),
 'proofs',coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'claimed_amount_minor',pr.claimed_amount_minor,'status',pr.status,'student_note',pr.student_note,'reviewer_note',pr.reviewer_note,'submitted_at',pr.submitted_at) order by pr.submitted_at desc) from public.payment_proofs pr where pr.student_id=s.id),'[]'::jsonb),
 'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(pay.id)) from public.payments pay where pay.student_id=s.id and pay.status='confirmed'),0),
 'confirmed_paid_minor',coalesce((select sum(pay.amount_minor) from public.payments pay where pay.student_id=s.id),0)
 ) into v_result from public.students s left join public.profiles p on p.id=s.profile_id where s.id=v_student and s.is_active;
 if v_result is null then raise exception 'Active student not found'; end if;
 perform public.write_audit('student_portal_viewed_as_admin','student',v_student::text,null,null,null,v_student,jsonb_build_object('access_path','scoped_impersonation'));
 return v_result;
end $function$;

CREATE OR REPLACE FUNCTION public.admin_get_student_dossier(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('view_financial_records');
  v_result jsonb;
begin
  perform 1 from public.get_student_money_ledger(p_student_id);

  select jsonb_build_object(
    'student',jsonb_build_object(
      'id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,
      'is_active',s.is_active,'profile_id',p.id,'full_name',p.full_name,'email',p.email,'account_active',p.is_active
    ),
    'payments',coalesce((
      select jsonb_agg(to_jsonb(pay) order by pay.payment_date desc,pay.created_at desc)
      from public.payments pay where pay.student_id=s.id
    ),'[]'::jsonb),
    'available_credit_minor',coalesce((
      select sum(public.payment_unallocated_minor(pay.id))
      from public.payments pay where pay.student_id=s.id and pay.status='confirmed'
    ),0),
    'obligations',coalesce((
      select jsonb_agg(jsonb_build_object(
        'obligation',to_jsonb(o),
        'outstanding_minor',public.obligation_outstanding_minor(o.id),
        'allocations',(select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at),'[]'::jsonb) from public.payment_allocations a where a.obligation_id=o.id),
        'waivers',(select coalesce(jsonb_agg(jsonb_build_object(
          'waiver',to_jsonb(w),
          'reinstatements',(select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at),'[]'::jsonb) from public.obligation_waiver_reinstatements r where r.waiver_id=w.id)
        ) order by w.created_at),'[]'::jsonb) from public.obligation_waivers w where w.obligation_id=o.id)
      ) order by o.due_at desc)
      from public.obligations o where o.student_id=s.id
    ),'[]'::jsonb),
    'proofs',coalesce((
      select jsonb_agg(to_jsonb(pr) order by pr.submitted_at desc)
      from public.payment_proofs pr where pr.student_id=s.id
    ),'[]'::jsonb)
  )
  into v_result
  from public.students s
  left join public.profiles p on p.id=s.profile_id
  where s.id=p_student_id;

  if v_result is null then raise exception 'Student not found'; end if;
  perform public.write_audit('student_dossier_viewed','student',p_student_id::text,null,null,null);
  return v_result;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_get_student_financial_snapshot(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_result jsonb;
begin
 perform public.require_super_admin();
 if public.current_impersonated_student_id() is distinct from p_student_id then raise exception 'Start impersonation session for this student first'; end if;
 select jsonb_build_object(
 'student_id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,
 'confirmed_paid_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.student_id=s.id),0),
 'scheduled_instalments_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id and o.obligation_type='instalment'),0),
 'outstanding_scheduled_minor',coalesce((select sum(public.obligation_outstanding_minor(o.id)) from public.obligations o where o.student_id=s.id),0),
 'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(p.id)) from public.payments p where p.student_id=s.id and p.status='confirmed'),0))
 into v_result from public.students s where s.id=p_student_id;
 if v_result is null then raise exception 'Student not found'; end if;
 perform public.write_audit('student_financial_snapshot_viewed','student',p_student_id::text,null,null,null,p_student_id);
 return v_result;
end $function$;

CREATE OR REPLACE FUNCTION public.admin_remove_student_obligation(p_obligation_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('remove_student_obligations');
  v_student_id uuid;
  v_target public.obligations%rowtype;
  v_delete_order uuid[];
  v_obligation_ids uuid[];
  v_obligations_before jsonb;
  v_allocations_before jsonb;
  v_waivers_before jsonb;
  v_before jsonb;
  v_late_fee_parent_ids jsonb;
  v_allocation_rows integer:=0;
  v_allocation_net bigint:=0;
  v_paid_total_before bigint:=0;
  v_paid_total_after bigint:=0;
  v_reallocated bigint:=0;
  v_available_credit bigint:=0;
  v_id uuid;
begin
  if p_obligation_id is null then
    raise exception 'Obligation id is required';
  end if;
  if coalesce(trim(p_reason),'')='' then
    raise exception 'A removal reason is required';
  end if;

  select o.student_id into v_student_id
  from public.obligations o
  where o.id=p_obligation_id;
  if not found then
    raise exception 'Obligation not found';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_student_id::text,20261229));
  perform 1 from public.students s where s.id=v_student_id for update;

  select * into v_target
  from public.obligations o
  where o.id=p_obligation_id
  for update;
  if not found then
    raise exception 'Obligation not found';
  end if;

  -- Collect the selected obligation and every dependent descendant. The path
  -- guard protects the traversal even if malformed parent links exist.
  with recursive descendants(id,depth,path) as (
    select o.id,0,array[o.id]::uuid[]
    from public.obligations o
    where o.id=p_obligation_id
    union all
    select child.id,d.depth+1,d.path||child.id
    from public.obligations child
    join descendants d on child.parent_obligation_id=d.id
    where not child.id=any(d.path)
  )
  select array_agg(id order by depth desc,id)
    into v_delete_order
  from descendants;

  if coalesce(cardinality(v_delete_order),0)=0 then
    raise exception 'Obligation not found';
  end if;
  v_obligation_ids:=v_delete_order;

  perform 1 from public.obligations o
  where o.id=any(v_obligation_ids)
  order by o.id
  for update;

  select coalesce(jsonb_agg(to_jsonb(o) order by o.created_at,o.id),'[]'::jsonb)
    into v_obligations_before
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select count(*)::integer,coalesce(sum(a.amount_minor),0)::bigint
    into v_allocation_rows,v_allocation_net
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
    into v_allocations_before
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'waiver',to_jsonb(w),
      'reinstatements',coalesce((
        select jsonb_agg(to_jsonb(r) order by r.created_at,r.id)
        from public.obligation_waiver_reinstatements r
        where r.waiver_id=w.id
      ),'[]'::jsonb)
    ) order by w.created_at,w.id
  ),'[]'::jsonb)
    into v_waivers_before
  from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(o.parent_obligation_id::text order by o.id)
    filter(where o.obligation_type='late_fee' and o.parent_obligation_id is not null),'[]'::jsonb)
    into v_late_fee_parent_ids
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_before
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  v_before:=jsonb_build_object(
    'student_id',v_student_id,
    'target_obligation_id',p_obligation_id,
    'target_obligation_type',v_target.obligation_type,
    'obligations',v_obligations_before,
    'allocations',v_allocations_before,
    'waivers_and_reinstatements',v_waivers_before,
    'allocation_rows',v_allocation_rows,
    'allocation_net_minor',v_allocation_net,
    'net_paid_total_minor',v_paid_total_before
  );

  -- Reversal allocation rows reference their original allocation rows with
  -- ON DELETE RESTRICT, so remove those children before the base allocations.
  delete from public.payment_allocations r
  where r.reverses_allocation_id in (
    select base.id
    from public.payment_allocations base
    where base.obligation_id=any(v_obligation_ids)
  );
  delete from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (
    select w.id from public.obligation_waivers w
    where w.obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  -- The recursive list is deepest-first, satisfying the self-referencing FK.
  foreach v_id in array v_delete_order loop
    delete from public.obligations where id=v_id;
  end loop;

  -- Do not leave released money idle when other obligations remain due.
  perform private.reconcile_student_late_fees(v_student_id); v_reallocated:=public.allocate_student_credit_oldest_first_internal(v_student_id);

  select coalesce(sum(public.payment_unallocated_minor(p.id)),0)::bigint
    into v_available_credit
  from public.payments p
  where p.student_id=v_student_id and p.status='confirmed';

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_after
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  if v_paid_total_after is distinct from v_paid_total_before then
    raise exception 'Obligation removal unexpectedly changed the student paid total';
  end if;

  perform public.write_audit(
    'obligation_removed',
    'obligation',
    p_obligation_id::text,
    trim(p_reason),
    v_before,
    jsonb_build_object(
      'removed',true,
      'removed_obligation_ids',to_jsonb(v_delete_order),
      'removed_obligation_count',cardinality(v_delete_order),
      'allocation_rows_removed',v_allocation_rows,
      'released_allocation_net_minor',v_allocation_net,
      'reallocated_to_other_obligations_minor',v_reallocated,
      'available_credit_minor',v_available_credit,
      'net_paid_total_before_minor',v_paid_total_before,
      'net_paid_total_after_minor',v_paid_total_after,
      'paid_total_changed',false,
      'removed_late_fee_parent_ids',v_late_fee_parent_ids
    )
  );

  return jsonb_build_object(
    'success',true,
    'student_id',v_student_id,
    'removed_obligation_id',p_obligation_id,
    'removed_obligation_count',cardinality(v_delete_order),
    'allocation_rows_removed',v_allocation_rows,
    'released_allocation_net_minor',v_allocation_net,
    'reallocated_to_other_obligations_minor',v_reallocated,
    'available_credit_minor',v_available_credit,
    'net_paid_total_before_minor',v_paid_total_before,
    'net_paid_total_after_minor',v_paid_total_after,
    'paid_total_changed',false
  );
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_reset_committee_password(p_profile_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid := public.require_permission('manage_committee_accounts'); v_profile public.profiles%rowtype; v_pw text; v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%'; i int;
begin
 select * into v_profile from public.profiles where id = p_profile_id for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role = 'student'::public.app_role then raise exception 'Use the student reset flow for student accounts.'; end if;
 v_pw := '';
 for i in 1..24 loop
  v_pw := v_pw || substr(v_alpha, 1 + (get_byte(extensions.gen_random_bytes(1),0) % length(v_alpha)), 1);
 end loop;
 update auth.users set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')), updated_at = now() where id = p_profile_id;
 if not found then raise exception 'This account has no sign-in record.'; end if;
 return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'password',v_pw);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_revoke_user_sessions(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_count integer;
begin
 if not exists(select 1 from public.profiles where id=p_user_id and role='student') then raise exception 'Student account not found'; end if;
 delete from auth.sessions where user_id=p_user_id;
 get diagnostics v_count=row_count;
 perform public.write_audit('student_sessions_revoked','profile',p_user_id::text,'Temporary password reset',null,jsonb_build_object('sessions_revoked',v_count));
 return v_count;
end $function$;

CREATE OR REPLACE FUNCTION public.admin_set_committee_active(p_profile_id uuid, p_is_active boolean, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid := public.require_permission('manage_committee_accounts'); v_profile public.profiles%rowtype;
begin
  if p_reason is null or length(trim(p_reason))=0 then raise exception 'A reason is required'; end if;
  if p_profile_id = v_actor then raise exception 'You cannot change the status of your own account.'; end if;
  select * into v_profile from public.profiles where id=p_profile_id for update;
  if not found then raise exception 'Account not found'; end if;
  if v_profile.role = 'student'::public.app_role then raise exception 'Use the student account controls for student accounts.'; end if;
  if not p_is_active and v_profile.role = 'super_admin'::public.app_role then
    if (select count(*) from public.profiles where role='super_admin'::public.app_role and is_active) <= 1 then
      raise exception 'Cannot deactivate the last active Super Admin.';
    end if;
  end if;
  update public.profiles set is_active = p_is_active where id = p_profile_id;
  perform public.write_audit(case when p_is_active then 'committee_account_reactivated' else 'committee_account_deactivated' end,
    'profile', p_profile_id::text, trim(p_reason),
    jsonb_build_object('is_active', v_profile.is_active), jsonb_build_object('is_active', p_is_active));
  return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'is_active',p_is_active);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_student_directory()
 RETURNS TABLE(student_id uuid, profile_id uuid, full_name text, email text, student_number text, package_fee_minor bigint, is_active boolean, profile_active boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.require_permission('view_students');
  if public.has_permission('view_financial_records') then
    perform count(*) from public.get_student_money_ledger(null);
  end if;
  return query
    select s.id,s.profile_id,p.full_name,p.email,s.student_number,
           s.package_fee_minor,s.is_active,coalesce(p.is_active,false)
    from public.students s
    left join public.profiles p on p.id=s.profile_id
    order by p.full_name nulls last,s.student_number;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_student_refunds(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('view_financial_records');
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id',r.id,'payment_id',r.payment_id,'amount_minor',r.amount_minor,
      'reason',r.reason,'recorded_by',r.recorded_by,'recorded_by_name',r.recorded_by_name,
      'created_at',r.created_at) order by r.created_at desc)
    from public.payment_refunds r where r.student_id=p_student_id
  ),'[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid;
  v_student uuid;
  v_proof uuid;
begin
  v_actor := public.require_super_admin();
  v_student := public.current_impersonated_student_id();
  if v_student is null then raise exception 'No active student impersonation session'; end if;
  if p_claimed_amount_minor is null or p_claimed_amount_minor <= 0 then
    raise exception 'Positive claimed amount required';
  end if;
  if p_storage_path is null or length(trim(p_storage_path))=0
     or split_part(p_storage_path,'/',1) <> v_student::text then
    raise exception 'Proof file must be stored in the impersonated student folder';
  end if;
  insert into public.payment_proofs(student_id,claimed_amount_minor,storage_path,student_note)
  values(v_student,p_claimed_amount_minor,trim(p_storage_path),nullif(trim(coalesce(p_student_note,'')),''))
  returning id into v_proof;
  perform public.write_audit(
    'payment_proof_submitted','payment_proof',v_proof::text,null,null,
    jsonb_build_object('student_id',v_student,'claimed_amount_minor',p_claimed_amount_minor),
    v_student,jsonb_build_object('performed_by_admin',v_actor,'access_path','scoped_impersonation')
  );
  return v_proof;
end;
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_deposit_round_audience(p_round_id uuid, p_audience_mode text, p_student_ids uuid[], p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('edit_round_audience');
  v_round public.deposit_rounds%rowtype;
  v_current_ids uuid[];
  v_desired_ids uuid[];
  v_added_ids uuid[];
  v_removed_ids uuid[];
  v_student_id uuid;
  v_obligation_id uuid;
  v_remove_result jsonb;
  v_scheduled bigint;
  v_paid_before bigint;
  v_paid_after bigint;
  v_affected_ids uuid[];
  v_removed_count integer:=0;
  v_released_minor bigint:=0;
  v_reallocated_minor bigint:=0;
  v_before jsonb;
  v_after jsonb;
begin
  if p_round_id is null then raise exception 'Round id is required'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  if coalesce(p_audience_mode,'') not in ('all','selected') then
    raise exception 'Audience must be all or selected';
  end if;

  perform pg_advisory_xact_lock(hashtext('cdls_deposit_schedule'));
  select * into v_round from public.deposit_rounds
  where id=p_round_id for update;
  if not found then raise exception 'Deposit round not found'; end if;

  if v_round.audience_mode='selected' then
    select coalesce(array_agg(m.student_id order by m.student_id),'{}'::uuid[])
      into v_current_ids
    from public.deposit_round_audience_members m
    where m.round_id=p_round_id;
  else
    select coalesce(array_agg(o.student_id order by o.student_id),'{}'::uuid[])
      into v_current_ids
    from public.obligations o
    where o.deposit_round_id=p_round_id and o.obligation_type='instalment';
  end if;

  if p_audience_mode='selected' then
    if coalesce(cardinality(p_student_ids),0)=0
       or array_position(p_student_ids,null::uuid) is not null
       or cardinality(p_student_ids)<>(select count(distinct x) from unnest(p_student_ids) x) then
      raise exception 'Select at least one unique student for this round';
    end if;
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_desired_ids
    from public.students s
    where s.id=any(p_student_ids)
      and (s.is_active or s.id=any(v_current_ids));
    if cardinality(v_desired_ids)<>cardinality(p_student_ids) then
      raise exception 'Selected students must be active, unless they are already members being retained';
    end if;
  elsif v_round.audience_mode='all' then
    -- Saving an existing all-student round preserves its historical membership
    -- snapshot. To add/remove individuals, switch it to Selected explicitly.
    v_desired_ids:=v_current_ids;
  else
    -- Switching a selected round back to Everyone includes all active students.
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_desired_ids
    from public.students s where s.is_active;
  end if;
  if cardinality(v_desired_ids)=0 then
    raise exception 'The round audience cannot be empty';
  end if;

  v_added_ids:=array(select x from unnest(v_desired_ids) x where not x=any(v_current_ids) order by x);
  v_removed_ids:=array(select x from unnest(v_current_ids) x where not x=any(v_desired_ids) order by x);
  if exists(
    select 1 from public.students s
    where s.id=any(v_added_ids) and not s.is_active
  ) then
    raise exception 'Only active students can be added to a round';
  end if;

  v_affected_ids:=array(select distinct x from unnest(v_current_ids||v_desired_ids) x order by x);
  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_affected_ids) x order by x;
  perform 1 from public.students s
  where s.id=any(v_affected_ids)
  order by s.id for update;
  select coalesce(sum(p.amount_minor),0)::bigint into v_paid_before
  from public.payments p
  where p.student_id=any(v_affected_ids) and p.status::text in ('confirmed','reversal');

  v_before:=jsonb_build_object(
    'round',to_jsonb(v_round),'audience_mode',v_round.audience_mode,
    'student_ids',to_jsonb(v_current_ids)
  );

  -- Validate package limits only for newly added students.
  for v_student_id in select unnest(v_added_ids) order by 1 loop
    select coalesce(sum(o.amount_minor),0) into v_scheduled
    from public.obligations o
    where o.student_id=v_student_id and o.obligation_type='instalment';
    if v_scheduled+v_round.amount_minor>(
      select s.package_fee_minor from public.students s where s.id=v_student_id
    ) then
      raise exception 'Round exceeds package fee for student %',v_student_id;
    end if;
  end loop;

  -- Audience first: the round's membership must be true before anything is
  -- billed against it, so the audience guard on obligations lets the added
  -- students through and keeps everybody else out.
  update public.deposit_rounds
  set audience_mode=p_audience_mode,updated_at=now()
  where id=p_round_id;

  delete from public.deposit_round_audience_members where round_id=p_round_id;
  if p_audience_mode='selected' then
    insert into public.deposit_round_audience_members(round_id,student_id)
    select p_round_id,x from unnest(v_desired_ids) x;
  end if;

  -- Remove first, through the unified obligation-removal path. This releases
  -- allocations (including for fully paid instalments) while preserving payments.
  foreach v_student_id in array v_removed_ids loop
    select o.id into v_obligation_id
    from public.obligations o
    where o.deposit_round_id=p_round_id
      and o.student_id=v_student_id
      and o.obligation_type='instalment'
    for update;
    if v_obligation_id is not null then
      v_remove_result:=public.admin_remove_student_obligation(v_obligation_id,p_reason);
      v_removed_count:=v_removed_count+coalesce((v_remove_result->>'removed_obligation_count')::integer,1);
      v_released_minor:=v_released_minor+coalesce((v_remove_result->>'released_allocation_net_minor')::bigint,0);
      v_reallocated_minor:=v_reallocated_minor+coalesce((v_remove_result->>'reallocated_to_other_obligations_minor')::bigint,0);
    end if;
  end loop;

  -- Add new audience members as obligations on this same round.
  foreach v_student_id in array v_added_ids loop
    insert into public.obligations(
      student_id,deposit_round_id,obligation_type,description,amount_minor,due_at,created_by
    ) values(
      v_student_id,p_round_id,'instalment',v_round.name,
      v_round.amount_minor,v_round.due_at,v_actor
    );
    v_reallocated_minor:=v_reallocated_minor+
      public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  select coalesce(sum(p.amount_minor),0)::bigint into v_paid_after
  from public.payments p
  where p.student_id=any(v_affected_ids)
    and p.status::text in ('confirmed','reversal');

  if v_paid_after is distinct from v_paid_before then
    raise exception 'Round audience update unexpectedly changed paid totals';
  end if;

  v_after:=jsonb_build_object(
    'audience_mode',p_audience_mode,'student_ids',to_jsonb(v_desired_ids),
    'added_student_ids',to_jsonb(v_added_ids),
    'removed_student_ids',to_jsonb(v_removed_ids),
    'removed_obligation_count',v_removed_count,
    'released_allocation_minor',v_released_minor,
    'reallocated_minor',v_reallocated_minor,
    'net_paid_total_before_minor',v_paid_before,
    'net_paid_total_after_minor',v_paid_after
  );

  perform public.write_audit(
    'deposit_round_audience_updated','deposit_round',p_round_id::text,
    trim(p_reason),v_before,v_after
  );

  return jsonb_build_object(
    'success',true,'round_id',p_round_id,'audience_mode',p_audience_mode,
    'student_count',cardinality(v_desired_ids),
    'added_count',cardinality(v_added_ids),'removed_count',cardinality(v_removed_ids),
    'removed_obligation_count',v_removed_count,
    'released_allocation_minor',v_released_minor,
    'reallocated_minor',v_reallocated_minor,
    'net_paid_total_before_minor',v_paid_before,
    'net_paid_total_after_minor',v_paid_after
  );
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_student_extra_charge_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('edit_extra_charge_amount');
 v_student_id uuid;
 v_target public.obligations%rowtype;
 v_net_allocated bigint:=0;
 v_excess bigint:=0;
 v_release bigint:=0;
 v_released bigint:=0;
 v_base record;
 v_reallocated bigint:=0;
 v_credit bigint:=0;
 v_paid_total_before bigint:=0;
 v_paid_total_after bigint:=0;
 v_wallet_allocated_after bigint:=0;
 v_wallet_total_after bigint:=0;
 v_outstanding_before bigint:=0;
 v_outstanding_after bigint:=0;
 v_net_allocated_after bigint:=0;
 v_allocations_before jsonb;
 v_allocations_after jsonb;
 v_before jsonb;
 v_after jsonb;
begin
 if p_obligation_id is null or p_amount_minor is null or p_amount_minor<=0 then
  raise exception 'Obligation and positive amount are required';
 end if;
 if coalesce(trim(p_reason),'')='' then
  raise exception 'A reason is required';
 end if;

 select o.student_id into v_student_id
 from public.obligations o
 where o.id=p_obligation_id;
 if not found then
  raise exception 'Extra charge not found';
 end if;

 perform pg_advisory_xact_lock(hashtextextended(v_student_id::text,20261229));
 perform 1 from public.students s where s.id=v_student_id for update;
 if not found then
  raise exception 'Student not found';
 end if;

 select * into v_target
 from public.obligations o
 where o.id=p_obligation_id
 for update;
 if not found then
  raise exception 'Extra charge not found';
 end if;
 if v_target.obligation_type<>'adjustment' or v_target.deposit_round_id is not null
    or v_target.parent_obligation_id is not null then
  raise exception 'Only an individual extra charge can be edited here';
 end if;

 v_outstanding_before:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_net_allocated
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
 into v_allocations_before
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(sum(p.amount_minor),0)::bigint
 into v_paid_total_before
 from public.payments p
 where p.student_id=v_student_id
   and p.status::text in ('confirmed','reversal');

 v_before:=jsonb_build_object(
  'student_id',v_student_id,
  'obligation',to_jsonb(v_target),
  'allocations',v_allocations_before,
  'net_allocated_minor',v_net_allocated,
  'outstanding_minor',v_outstanding_before,
  'net_paid_total_minor',v_paid_total_before
 );

 -- An edit changes the current positive allocation rows in place. It does not
 -- create payment-reversal rows; those remain reserved for reversing payments.
 if v_net_allocated>p_amount_minor then
  v_excess:=v_net_allocated-p_amount_minor;
  for v_base in
   select a.id,a.amount_minor
   from public.payment_allocations a
   join public.payments p on p.id=a.payment_id
   where a.obligation_id=p_obligation_id
     and a.reverses_allocation_id is null
     and a.amount_minor>0
     and p.status='confirmed'
     and not exists(
       select 1 from public.payments pr
       where pr.reverses_payment_id=p.id and pr.status='reversal'
     )
   order by a.created_at desc,a.id desc
   for update of a
  loop
   exit when v_excess<=0;
   v_release:=least(v_excess,v_base.amount_minor);
   if v_release>0 then
    if v_release=v_base.amount_minor then
     delete from public.payment_allocations where id=v_base.id;
    else
     update public.payment_allocations
     set amount_minor=amount_minor-v_release
     where id=v_base.id;
    end if;
    v_excess:=v_excess-v_release;
    v_released:=v_released+v_release;
   end if;
  end loop;
  if v_excess>0 then
   raise exception 'Could not safely release the excess allocation. No changes were saved.';
  end if;
 end if;

 update public.obligations
 set amount_minor=p_amount_minor
 where id=p_obligation_id;

 -- Apply released and previously available credit oldest-first. Any unfunded
 -- increase remains outstanding; no payment amount is changed.
 v_reallocated:=public.allocate_student_credit_oldest_first_internal(v_student_id);

 v_outstanding_after:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_net_allocated_after
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select coalesce(sum(public.payment_unallocated_minor(p.id)),0)::bigint
 into v_credit
 from public.payments p
 where p.student_id=v_student_id and p.status='confirmed';

 select coalesce(sum(p.amount_minor),0)::bigint
 into v_paid_total_after
 from public.payments p
 where p.student_id=v_student_id
   and p.status::text in ('confirmed','reversal');

 if v_paid_total_after is distinct from v_paid_total_before then
  raise exception 'The paid total changed unexpectedly. No changes were saved.';
 end if;

 -- Wallet reconciliation: net paid equals net allocations plus available credit.
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_wallet_allocated_after
 from public.payment_allocations a
 join public.payments p on p.id=a.payment_id
 where p.student_id=v_student_id;
 v_wallet_total_after:=v_wallet_allocated_after+v_credit+coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=v_student_id),0);
 if v_wallet_total_after is distinct from v_paid_total_after then
  raise exception 'The student wallet did not reconcile. No changes were saved.';
 end if;
 if v_net_allocated_after>p_amount_minor then
  raise exception 'The charge allocation exceeds the updated amount. No changes were saved.';
 end if;

 select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
 into v_allocations_after
 from public.payment_allocations a
 where a.obligation_id=p_obligation_id;

 select to_jsonb(o) into v_after
 from public.obligations o
 where o.id=p_obligation_id;

 v_after:=jsonb_build_object(
  'obligation',v_after,
  'allocations',v_allocations_after,
  'net_allocated_minor',v_net_allocated_after,
  'outstanding_minor',v_outstanding_after,
  'released_allocation_minor',v_released,
  'reallocated_to_obligations_minor',v_reallocated,
  'available_credit_minor',v_credit,
  'net_paid_total_before_minor',v_paid_total_before,
  'net_paid_total_after_minor',v_paid_total_after,
  'wallet_allocated_after_minor',v_wallet_allocated_after,
  'wallet_total_after_minor',v_wallet_total_after,
  'wallet_reconciled',true,
  'paid_total_changed',false,
  'allocation_policy','edit current allocation rows in place; release excess; reallocate available credit oldest-first'
 );

 perform public.write_audit(
  'student_extra_charge_amount_updated','obligation',p_obligation_id::text,
  trim(p_reason),v_before,v_after
 );

 return jsonb_build_object(
  'success',true,
  'student_id',v_student_id,
  'obligation_id',p_obligation_id,
  'old_amount_minor',v_target.amount_minor,
  'new_amount_minor',p_amount_minor,
  'released_allocation_minor',v_released,
  'reallocated_to_obligations_minor',v_reallocated,
  'available_credit_minor',v_credit,
  'outstanding_before_minor',v_outstanding_before,
  'outstanding_after_minor',v_outstanding_after,
  'net_paid_total_before_minor',v_paid_total_before,
  'net_paid_total_after_minor',v_paid_total_after,
  'wallet_allocated_after_minor',v_wallet_allocated_after,
  'wallet_total_after_minor',v_wallet_total_after,
  'wallet_reconciled',true,
  'paid_total_changed',false
 );
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_student_obligation_due_date(p_student_id uuid, p_obligation_id uuid, p_due_at date, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('edit_payment_schedule'); v_old date;
begin
 if p_due_at is null or coalesce(trim(p_reason),'')='' then raise exception 'New due date and reason are required'; end if;
 select due_at into v_old from public.obligations where id=p_obligation_id and student_id=p_student_id and obligation_type='instalment' for update;
 if not found then raise exception 'Student instalment not found'; end if;
 update public.obligations set due_at=p_due_at where id=p_obligation_id;
 perform public.write_audit('student_obligation_deadline_changed','obligation',p_obligation_id::text,trim(p_reason),jsonb_build_object('due_at',v_old),jsonb_build_object('due_at',p_due_at),null,jsonb_build_object('student_id',p_student_id));
perform private.reconcile_student_late_fees(p_student_id); perform public.allocate_student_credit_oldest_first_internal(p_student_id); end $function$;

CREATE OR REPLACE FUNCTION public.allocate_payment_oldest_first_internal(p_payment_id uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_student_id uuid;
  v_remaining bigint;
  v_oid uuid;
  v_alloc bigint;
  v_total bigint:=0;
begin
  select student_id into v_student_id
  from public.payments
  where id=p_payment_id and status='confirmed'
  for update;
  if v_student_id is null then raise exception 'Confirmed payment not found'; end if;

  v_remaining:=public.payment_unallocated_minor(p_payment_id);
  for v_oid in
    select o.id
    from public.obligations o
    where o.student_id=v_student_id
      and public.obligation_outstanding_minor(o.id)>0
    order by o.due_at,o.created_at,o.id
    for update
  loop
    exit when v_remaining<=0;
    v_alloc:=least(v_remaining,public.obligation_outstanding_minor(v_oid));
    if v_alloc>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor)
      values(p_payment_id,v_oid,v_alloc);
      v_remaining:=v_remaining-v_alloc;
      v_total:=v_total+v_alloc;
    end if;
  end loop;
  return v_total;
end
$function$;

CREATE OR REPLACE FUNCTION public.allocate_student_credit_oldest_first_internal(p_student_id uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_payment record;
  v_obligation record;
  v_payment_remaining bigint;
  v_allocation bigint;
  v_total bigint := 0;
begin
  if p_student_id is null then
    raise exception 'Student id is required';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text, 20261229));

  for v_payment in
    select p.id
    from public.payments p
    where p.student_id = p_student_id
      and p.status = 'confirmed'
    order by p.payment_date, p.created_at, p.id
    for update
  loop
    v_payment_remaining := public.payment_unallocated_minor(v_payment.id);
    if coalesce(v_payment_remaining, 0) <= 0 then
      continue;
    end if;

    for v_obligation in
      select o.id
      from public.obligations o
      where o.student_id = p_student_id
        and public.obligation_outstanding_minor(o.id) > 0
      order by o.due_at, o.created_at, o.id
      for update
    loop
      exit when v_payment_remaining <= 0;

      v_allocation := least(
        v_payment_remaining,
        public.obligation_outstanding_minor(v_obligation.id)
      );

      if v_allocation > 0 then
        insert into public.payment_allocations(payment_id, obligation_id, amount_minor)
        values (v_payment.id, v_obligation.id, v_allocation);

        v_payment_remaining := v_payment_remaining - v_allocation;
        v_total := v_total + v_allocation;
      end if;
    end loop;
  end loop;

  return v_total;
end
$function$;

CREATE OR REPLACE FUNCTION public.approve_payment_proof(p_proof_id uuid, p_payment_method payment_method, p_payment_date date DEFAULT cairo_today(), p_payment_reference text DEFAULT NULL::text, p_reviewer_note text DEFAULT NULL::text, p_approved_amount_minor bigint DEFAULT NULL::bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('approve_proofs');
  v_proof public.payment_proofs%rowtype;
  v_payment uuid;
  v_amount bigint;
begin
  select * into v_proof from public.payment_proofs where id=p_proof_id for update;
  if not found then raise exception 'Payment proof not found'; end if;
  if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
  v_amount:=coalesce(p_approved_amount_minor,v_proof.claimed_amount_minor);
  if v_amount is null or v_amount<=0 then raise exception 'Approved amount must be positive'; end if;
  perform 1 from public.students where id=v_proof.student_id for update;
  insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
  values(v_proof.student_id,'confirmed',v_amount,p_payment_method,p_payment_reference,
   coalesce(p_payment_date,public.cairo_today()),
   concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
  returning id into v_payment;
  perform public.allocate_payment_oldest_first_internal(v_payment);
  update public.payment_proofs set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
    reviewed_at=now(),resulting_payment_id=v_payment,approved_amount_minor=v_amount where id=p_proof_id;
  perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
    jsonb_build_object('status','pending','claimed_amount_minor',v_proof.claimed_amount_minor),
    jsonb_build_object('status','approved','payment_id',v_payment,'claimed_amount_minor',v_proof.claimed_amount_minor,'approved_amount_minor',v_amount));
  perform private.reconcile_student_late_fees(v_proof.student_id);
  return v_payment;
end $function$;

CREATE OR REPLACE FUNCTION public.assess_late_fees(p_as_of_date date DEFAULT CURRENT_DATE)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;

CREATE OR REPLACE FUNCTION public.assess_student_late_fee(p_student_id uuid, p_parent_obligation_id uuid, p_as_of_date date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;

CREATE OR REPLACE FUNCTION public.auto_allocate_student_credit_after_obligation_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.allocate_student_credit_oldest_first_internal(new.student_id);
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION public.cairo_today()
 RETURNS date
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select (now() at time zone 'Africa/Cairo')::date
$function$;

CREATE OR REPLACE FUNCTION public.claim_initial_super_admin()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid := (select auth.uid());
 v_email text := lower(coalesce(auth.jwt()->>'email',''));
 v_verified boolean := coalesce((auth.jwt()->>'email_verified')::boolean,false);
 v_name text;
begin
 if v_actor is null then
  raise exception 'Sign in first' using errcode='28000';
 end if;
 if v_email <> 'philo41108@gmail.com' or not v_verified then
  raise exception 'A verified sign-in with the pre-authorized Super Admin email is required' using errcode='42501';
 end if;
 if not exists(select 1 from auth.users u where u.id=v_actor and lower(u.email)=v_email and u.email_confirmed_at is not null) then
  raise exception 'Verified Auth account not found' using errcode='42501';
 end if;
 if exists(select 1 from public.profiles p where p.role='super_admin') then
  raise exception 'Initial Super Admin has already been claimed' using errcode='42501';
 end if;
 select coalesce(nullif(trim(u.raw_user_meta_data->>'full_name'),''),v_email)
 into v_name from auth.users u where u.id=v_actor;
 insert into public.profiles(id,full_name,email,role,is_active)
 values(v_actor,v_name,v_email,'super_admin',true)
 on conflict(id) do update set full_name=excluded.full_name,email=excluded.email,role='super_admin',is_active=true,updated_at=now();
 perform public.write_audit('initial_super_admin_claimed','profile',v_actor::text,'Initial owner account bootstrap',null,
  jsonb_build_object('email',v_email,'role','super_admin'));
 return jsonb_build_object('success',true,'role','super_admin','email',v_email);
end
$function$;

CREATE OR REPLACE FUNCTION public.clear_committee_user_permission_override(p_user_id uuid, p_permission_key text, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_old boolean;
begin
 if p_reason is null or length(trim(p_reason))=0 then raise exception 'A reason is required'; end if;
 select is_enabled into v_old from public.user_permission_overrides where user_id=p_user_id and permission_key=p_permission_key for update;
 delete from public.user_permission_overrides where user_id=p_user_id and permission_key=p_permission_key;
 perform public.write_audit('committee_user_permission_override_cleared','user_permission_override',p_user_id::text,p_reason,
 jsonb_build_object('permission_key',p_permission_key,'is_enabled',v_old),null);
end $function$;

CREATE OR REPLACE FUNCTION public.complete_password_change()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_user uuid := (select auth.uid());
begin
  if v_user is null then raise exception 'Authentication required' using errcode='42501'; end if;
  update public.profiles
  set must_change_password=false, updated_at=now()
  where id=v_user and is_active=true and must_change_password=true;
  if not found then raise exception 'No pending password change for this account'; end if;
  perform public.write_audit('temporary_password_changed','profile',v_user::text,null,null,
    jsonb_build_object('must_change_password',false));
end;
$function$;

CREATE OR REPLACE FUNCTION public.create_deposit_round(p_name text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint DEFAULT 0, p_description text DEFAULT NULL::text, p_sequence_no integer DEFAULT NULL::integer, p_allow_over_package_fee boolean DEFAULT false, p_audience_mode text DEFAULT 'all'::text, p_student_ids uuid[] DEFAULT NULL::uuid[], p_reason text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('create_deposit_rounds');
  v_round uuid;
  v_seq integer;
  v_student_id uuid;
  v_student_ids uuid[];
  v_scheduled bigint;
  v_package_fee bigint;
begin
  if p_name is null or length(trim(p_name))=0
     or p_amount_minor is null or p_amount_minor<=0
     or p_due_at is null or coalesce(p_late_fee_minor,0)<0
     or coalesce(trim(p_reason),'')='' then
    raise exception 'Invalid deposit round details or missing reason';
  end if;
  if coalesce(p_audience_mode,'') not in ('all','selected') then
    raise exception 'Audience must be all or selected';
  end if;
  if p_audience_mode='selected' then
    if coalesce(cardinality(p_student_ids),0)=0
       or array_position(p_student_ids,null::uuid) is not null
       or cardinality(p_student_ids)<>(select count(distinct x) from unnest(p_student_ids) x) then
      raise exception 'Select at least one unique student for this round';
    end if;
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_student_ids
    from public.students s
    where s.is_active and s.id=any(p_student_ids);
    if cardinality(v_student_ids)<>cardinality(p_student_ids) then
      raise exception 'Every selected student must exist and be active';
    end if;
  else
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_student_ids
    from public.students s
    where s.is_active;
  end if;
  if cardinality(v_student_ids)=0 then
    raise exception 'There are no active students in this audience';
  end if;

  if p_allow_over_package_fee
     and public.current_app_role() is distinct from 'super_admin'::public.app_role then
    raise exception 'Only Super Admin can override package fee limit' using errcode='42501';
  end if;

  perform pg_advisory_xact_lock(hashtext('cdls_deposit_schedule'));
  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_student_ids) x order by x;
  perform 1 from public.students s
  where s.id=any(v_student_ids)
  order by s.id for update;

  select coalesce(max(sequence_no),0)+1 into v_seq
  from public.deposit_rounds;
  if p_sequence_no is not null then v_seq:=p_sequence_no; end if;
  if exists(select 1 from public.deposit_rounds where sequence_no=v_seq) then
    raise exception 'Sequence number already in use';
  end if;

  if not p_allow_over_package_fee then
    for v_student_id in select unnest(v_student_ids) order by 1 loop
      select s.package_fee_minor,
             coalesce((select sum(o.amount_minor)
                       from public.obligations o
                       where o.student_id=s.id and o.obligation_type='instalment'),0)
        into v_package_fee,v_scheduled
      from public.students s where s.id=v_student_id;
      if v_scheduled+p_amount_minor>v_package_fee then
        raise exception 'Round exceeds package fee for student %',v_student_id;
      end if;
    end loop;
  end if;

  insert into public.deposit_rounds(
    name,description,amount_minor,due_at,late_fee_minor,sequence_no,created_by,audience_mode
  ) values(
    trim(p_name),nullif(trim(p_description),''),p_amount_minor,p_due_at,
    coalesce(p_late_fee_minor,0),v_seq,v_actor,p_audience_mode
  ) returning id into v_round;

  if p_audience_mode='selected' then
    insert into public.deposit_round_audience_members(round_id,student_id)
    select v_round,x from unnest(v_student_ids) x;
  end if;

  for v_student_id in select unnest(v_student_ids) order by 1 loop
    insert into public.obligations(
      student_id,deposit_round_id,obligation_type,description,amount_minor,due_at,created_by
    ) values(
      v_student_id,v_round,'instalment',trim(p_name),p_amount_minor,p_due_at,v_actor
    );
    perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  perform public.write_audit(
    'deposit_round_created','deposit_round',v_round::text,trim(p_reason),null,
    jsonb_build_object(
      'name',trim(p_name),'description',nullif(trim(p_description),''),
      'amount_minor',p_amount_minor,'due_at',p_due_at,
      'late_fee_minor',coalesce(p_late_fee_minor,0),'sequence_no',v_seq,
      'audience_mode',p_audience_mode,'student_ids',to_jsonb(v_student_ids)
    )
  );
  return v_round;
end
$function$;

CREATE OR REPLACE FUNCTION public.current_app_role()
 RETURNS app_role
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select p.role
 from public.profiles p
 where p.id=(select auth.uid())
   and p.is_active=true
   and p.must_change_password=false
$function$;

CREATE OR REPLACE FUNCTION public.current_impersonated_student_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select student_id from public.impersonation_sessions where admin_user_id=(select auth.uid()) and ended_at is null order by started_at desc limit 1
$function$;

CREATE OR REPLACE FUNCTION public.current_student_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select s.id
 from public.students s
 join public.profiles p on p.id=s.profile_id
 where p.id=(select auth.uid())
   and p.is_active=true
   and p.must_change_password=false
   and s.is_active=true
$function$;

CREATE OR REPLACE FUNCTION public.edit_deposit_round(p_round_id uuid, p_name text, p_description text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('edit_payment_schedule'); v_old public.deposit_rounds%rowtype; v_ob record; v_alloc record; v_allocated bigint; v_release bigint; v_take bigint;
begin
  if coalesce(trim(p_name),'')='' or p_amount_minor<=0 or p_late_fee_minor<0 or p_due_at is null or coalesce(trim(p_reason),'')='' then raise exception 'Invalid round details or missing reason'; end if;
  select * into v_old from public.deposit_rounds where id=p_round_id for update;
  if not found then raise exception 'Payment round not found'; end if;
  update public.deposit_rounds set name=trim(p_name),description=nullif(trim(p_description),''),amount_minor=p_amount_minor,due_at=p_due_at,late_fee_minor=p_late_fee_minor,updated_at=now() where id=p_round_id;
  -- The round's amount is the single source of truth for its instalment, so the
  -- obligations created from this round move with it. The guard above already
  -- refuses an amount change once any payment is allocated against the round,
  -- so no allocated obligation can be rewritten here. Late-fee obligations are
  -- left alone: an assessed fee is a money record.
  -- A rename or an amount change must not move anyone's deadline. The round's
  -- due date is only carried onto its instalments when the edit actually
  -- changes it, so per-student due dates set through the dossier survive a
  -- rename instead of pushing an extended student into a late fee.
  update public.obligations
     set description=trim(p_name),
         amount_minor=p_amount_minor,
         due_at=case when p_due_at is distinct from v_old.due_at then p_due_at else due_at end
   where deposit_round_id=p_round_id and obligation_type='instalment';

  -- The amount can now change after payments have been allocated. Money already
  -- paid is never rewritten: allocations stay on their payments. Where a
  -- student had allocated more than the new instalment amount, the excess is
  -- released from that instalment and re-applied oldest-first through the same
  -- credit path every other release uses, so it lands wherever else the student
  -- owes money and otherwise stays as available credit. Assessed late fees are
  -- separate obligations and are not touched.
  for v_ob in
    select o.id as obligation_id, o.student_id
    from public.obligations o
    where o.deposit_round_id=p_round_id and o.obligation_type='instalment'
  loop
    select coalesce(sum(a.amount_minor),0)::bigint into v_allocated
    from public.payment_allocations a
    join public.payments p on p.id=a.payment_id
    where a.obligation_id=v_ob.obligation_id and p.status='confirmed';
    if v_allocated>p_amount_minor then
      v_release:=v_allocated-p_amount_minor;
      for v_alloc in
        select a.id,a.amount_minor
        from public.payment_allocations a
        join public.payments p on p.id=a.payment_id
        where a.obligation_id=v_ob.obligation_id and p.status='confirmed'
        order by p.payment_date desc,p.created_at desc,a.id desc
        for update of a
      loop
        exit when v_release<=0;
        v_take:=least(v_release,v_alloc.amount_minor);
        if v_take=v_alloc.amount_minor then
          delete from public.payment_allocations where id=v_alloc.id;
        else
          update public.payment_allocations set amount_minor=amount_minor-v_take where id=v_alloc.id;
        end if;
        v_release:=v_release-v_take;
      end loop;
      if v_release>0 then raise exception 'Could not release the excess allocation for this round'; end if;
      -- The released money is NOT re-allocated to another obligation or another
      -- round. It becomes available credit on that student and stays there until
      -- the student's own actions or a refund move it.
    end if;
  end loop;
  perform private.reconcile_student_late_fees(s.student_id) from (select distinct student_id from public.obligations where deposit_round_id = p_round_id) s; perform public.allocate_student_credit_oldest_first_internal(s.student_id) from (select distinct student_id from public.obligations where deposit_round_id = p_round_id) s; perform public.write_audit('deposit_round_edited','deposit_round',p_round_id::text,trim(p_reason),to_jsonb(v_old),jsonb_build_object('name',trim(p_name),'description',p_description,'amount_minor',p_amount_minor,'due_at',p_due_at,'late_fee_minor',p_late_fee_minor));
end $function$;

CREATE OR REPLACE FUNCTION public.end_student_impersonation(p_session_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_student uuid;
begin
 update public.impersonation_sessions set ended_at=now(),ended_reason='Administrator exited student view'
 where id=p_session_id and admin_user_id=v_actor and ended_at is null returning student_id into v_student;
 if v_student is null then raise exception 'Open impersonation session not found'; end if;
 perform public.write_audit('student_impersonation_ended','impersonation_session',p_session_id::text,null,null,jsonb_build_object('student_id',v_student));
end $function$;

CREATE OR REPLACE FUNCTION public.enforce_round_audience_on_obligation_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if new.obligation_type='instalment' and new.deposit_round_id is not null then
    if not public.round_is_billable_to_student(new.deposit_round_id,new.student_id) then
      perform public.write_audit(
        'round_obligation_skipped_outside_audience','deposit_round',new.deposit_round_id::text,
        'Student is not in this round''s audience, so the round was not billed to them',
        null,null,null,
        jsonb_build_object(
          'student_id',new.student_id,
          'amount_minor',new.amount_minor,
          'description',new.description,
          'due_at',new.due_at
        )
      );
      return null;
    end if;
  end if;
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_student_financial_snapshot(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_result jsonb;
begin
  perform public.require_permission('view_financial_records');
  select jsonb_build_object(
    'student_id',s.id,
    'student_number',s.student_number,
    'package_fee_minor',s.package_fee_minor,
    'confirmed_paid_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.student_id=s.id),0),
    'scheduled_instalments_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id and o.obligation_type='instalment'),0),
    'scheduled_obligations_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id),0),
    'outstanding_scheduled_minor',coalesce((select sum(public.obligation_outstanding_minor(o.id)) from public.obligations o where o.student_id=s.id),0),
    'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(p.id)) from public.payments p where p.student_id=s.id and p.status='confirmed'),0)
  ) into v_result
  from public.students s
  where s.id=p_student_id and s.is_active;
  if v_result is null then raise exception 'Active student not found'; end if;
  perform public.write_audit('student_financial_snapshot_viewed','student',p_student_id::text,null,null,null,null,
    jsonb_build_object('access_path','committee_financial_snapshot'));
  return v_result;
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_student_money_ledger(p_student_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(student_id uuid, student_number text, balance_minor bigint, ledger jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_student uuid;
  v_parent record;
  v_fee record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid := auth.uid();
begin
  if p_student_id is null then
    if not public.has_permission('view_financial_records') then
      raise exception 'Permission denied' using errcode = '42501';
    end if;
  elsif p_student_id is distinct from public.current_student_id()
        and not public.has_permission('view_financial_records') then
    raise exception 'Permission denied' using errcode = '42501';
  end if;

  select nullif(setting_value #>> '{}','null')::date
    into v_grace
  from public.settings
  where setting_key='global_deadline_extension_date';

  for v_student in
    select s.id
    from public.students s
    where (p_student_id is null or s.id=p_student_id)
      and (public.has_permission('view_financial_records') or s.id=public.current_student_id())
    order by s.id
  loop
    perform private.reconcile_student_late_fees(v_student);
  end loop;

  return query
  with selected_students as (
    select s.id, s.student_number
    from public.students s
    where (p_student_id is null or s.id=p_student_id)
      and (public.has_permission('view_financial_records') or s.id=public.current_student_id())
  ),
  raw_entries as (
    select
      p.student_id as sid,
      (p.payment_date::timestamp at time zone 'Africa/Cairo') as occurred_at,
      case when p.status::text='reversal' then 'payment_reversal' else 'payment' end as entry_type,
      p.id as entry_id,
      coalesce(p.notes,p.payment_reference,case when p.status::text='reversal' then 'Payment reversal' else 'Confirmed payment' end) as description,
      p.amount_minor::bigint as amount_minor,
      10 as ordering,
      null::uuid as obligation_id,
      null::bigint as net_waived_minor,
      null::bigint as net_obligation_minor,
      null::bigint as remaining_minor
    from public.payments p
    where p.status::text in ('confirmed','reversal')

    union all

    select
      r.student_id,
      r.created_at,
      'payment_refund'::text,
      r.id,
      coalesce(nullif(trim(r.reason),''),'Student refund'),
      -r.amount_minor::bigint,
      15,
      null::uuid,
      null::bigint,
      null::bigint,
      null::bigint
    from public.payment_refunds r

    union all

    select
      o.student_id,
      o.created_at,
      'obligation'::text,
      o.id,
      o.description,
      -o.amount_minor::bigint,
      20,
      o.id,
      coalesce((
        select sum(greatest(0,w.amount_minor-coalesce((
          select sum(r.amount_minor)
          from public.obligation_waiver_reinstatements r
          where r.waiver_id=w.id
        ),0)))
        from public.obligation_waivers w
        where w.obligation_id=o.id
      ),0)::bigint,
      (
        o.amount_minor-coalesce((
          select sum(greatest(0,w.amount_minor-coalesce((
            select sum(r.amount_minor)
            from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)))
          from public.obligation_waivers w
          where w.obligation_id=o.id
        ),0)
      )::bigint,
      public.obligation_outstanding_minor(o.id)::bigint
    from public.obligations o

    union all

    select
      o.student_id,
      w.created_at,
      'waiver'::text,
      w.id,
      coalesce(w.reason,'Obligation waiver'),
      w.amount_minor::bigint,
      30,
      w.obligation_id,
      null::bigint,
      null::bigint,
      null::bigint
    from public.obligation_waivers w
    join public.obligations o on o.id=w.obligation_id

    union all

    select
      o.student_id,
      r.created_at,
      'waiver_reinstatement'::text,
      r.id,
      coalesce(r.reason,'Waiver reinstatement'),
      -r.amount_minor::bigint,
      40,
      w.obligation_id,
      null::bigint,
      null::bigint,
      null::bigint
    from public.obligation_waiver_reinstatements r
    join public.obligation_waivers w on w.id=r.waiver_id
    join public.obligations o on o.id=w.obligation_id
  ),
  scoped_entries as (
    select e.*
    from raw_entries e
    join selected_students s on s.id=e.sid
  ),
  running as (
    select
      e.*,
      sum(e.amount_minor) over (
        partition by e.sid
        order by e.occurred_at,e.ordering,e.entry_id
        rows between unbounded preceding and current row
      )::bigint as running_balance_minor
    from scoped_entries e
  ),
  grouped as (
    select
      r.sid,
      jsonb_agg(
        jsonb_build_object(
          'date',r.occurred_at,
          'type',r.entry_type,
          'entry_id',r.entry_id,
          'description',r.description,
          'amount_minor',r.amount_minor,
          'obligation_id',r.obligation_id,
          'net_waived_minor',r.net_waived_minor,
          'net_obligation_minor',r.net_obligation_minor,
          'remaining_minor',r.remaining_minor,
          'running_balance_minor',r.running_balance_minor
        )
        order by r.occurred_at,r.ordering,r.entry_id
      ) as ledger,
      (array_agg(r.running_balance_minor order by r.occurred_at desc,r.ordering desc,r.entry_id desc))[1] as balance_minor
    from running r
    group by r.sid
  )
  select
    s.id,
    s.student_number,
    coalesce(g.balance_minor,0)::bigint,
    coalesce(g.ledger,'[]'::jsonb)
  from selected_students s
  left join grouped g on g.sid=s.id
  order by s.student_number;
end
$function$;

CREATE OR REPLACE FUNCTION public.has_permission(required_permission text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id uuid := (select auth.uid());
  v_role public.app_role;
  v_override boolean;
  v_default boolean;
begin
  select p.role into v_role
  from public.profiles p
  where p.id=v_user_id and p.is_active=true and p.must_change_password=false;
  if v_role is null then return false; end if;
  if v_role='super_admin' then return true; end if;
  if v_role<>'committee_member' then return false; end if;
  select upo.is_enabled into v_override
  from public.user_permission_overrides upo
  where upo.user_id=v_user_id and upo.permission_key=required_permission;
  if found then return v_override; end if;
  select rp.is_enabled into v_default
  from public.role_permissions rp
  where rp.role=v_role and rp.permission_key=required_permission;
  return coalesce(v_default,false);
end;
$function$;

CREATE OR REPLACE FUNCTION public.list_student_password_reset_requests()
 RETURNS TABLE(id uuid, typed_email text, typed_name text, requested_at timestamp with time zone, matched_student_id uuid, matched_name text, matched_number text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('manage_password_reset_requests');
begin
  return query
  select r.id,
         r.typed_email,
         r.typed_name,
         r.requested_at,
         s.id,
         p.full_name,
         s.student_number
  from public.student_password_reset_requests r
  left join lateral (
    select st.id, st.student_number, st.profile_id
    from public.students st
    join public.profiles pr on pr.id=st.profile_id
    where st.is_active
      and pr.is_active
      and pr.role='student'::public.app_role
      and (
        case when r.typed_email is not null
             then lower(btrim(pr.email))=lower(btrim(r.typed_email))
             else lower(btrim(st.student_number))=lower(btrim(r.student_number))
        end
      )
    limit 1
  ) s on true
  left join public.profiles p on p.id=s.profile_id
  where r.status='pending'
  order by r.requested_at;
end
$function$;

CREATE OR REPLACE FUNCTION public.lock_active_students_before_round_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_student_id uuid;
begin
 for v_student_id in select s.id from public.students s where s.is_active order by s.id for update loop null; end loop;
 return new;
end $function$;

CREATE OR REPLACE FUNCTION public.obligation_outstanding_minor(p_obligation_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  from public.obligations o
  where o.id=p_obligation_id
$function$;

CREATE OR REPLACE FUNCTION public.payment_unallocated_minor(p_payment_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when exists(
   select 1 from public.payments reversal
   where reversal.reverses_payment_id=p.id and reversal.status='reversal'
 )
 then 0::bigint
 else greatest(
   p.amount_minor
   - coalesce((select sum(a.amount_minor) from public.payment_allocations a where a.payment_id=p.id),0)
   - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.payment_id=p.id),0),
   0
 )::bigint end
 from public.payments p
 where p.id=p_payment_id and p.status='confirmed'
$function$;

CREATE OR REPLACE FUNCTION public.prevent_reversal_of_refunded_payment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if new.reverses_payment_id is not null and exists(
   select 1 from public.payment_refunds r where r.payment_id=new.reverses_payment_id
 ) then
   raise exception 'Payment has recorded refunds and cannot be reversed';
 end if;
 return new;
end $function$;

CREATE OR REPLACE FUNCTION public.preview_late_fee_assessment(p_as_of_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Late-fee previews are disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;

CREATE OR REPLACE FUNCTION public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date DEFAULT cairo_today(), p_payment_reference text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('record_payments'); v_payment uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_student_id is null then raise exception 'Student and positive payment amount required'; end if;
 perform 1 from public.students where id=p_student_id for update;
 if not found then raise exception 'Student not found'; end if;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(p_student_id,'confirmed',p_amount_minor,p_payment_method,p_payment_reference,coalesce(p_payment_date,public.cairo_today()),p_notes,v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 perform public.write_audit('confirmed_payment_recorded','payment',v_payment::text,null,null,
  jsonb_build_object('student_id',p_student_id,'amount_minor',p_amount_minor,'payment_method',p_payment_method,'payment_date',coalesce(p_payment_date,public.cairo_today())));
 perform private.reconcile_student_late_fees(p_student_id);
 return v_payment;
end
$function$;

CREATE OR REPLACE FUNCTION public.record_payment_refund(p_student_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('refund_student_credit');
  v_credit bigint;
  v_after bigint;
  v_remaining bigint;
  v_take bigint;
  v_name text;
  v_ids uuid[]:='{}'::uuid[];
  v_id uuid;
  v_pay record;
begin
  if p_amount_minor is null or p_amount_minor<=0 then
    raise exception 'Enter a refund amount greater than zero.';
  end if;
  if p_reason is null or length(trim(p_reason))=0 then
    raise exception 'A refund reason is required.';
  end if;

  perform 1 from public.students where id=p_student_id for update;
  if not found then raise exception 'Student not found.'; end if;

  select p.full_name into v_name from public.profiles p where p.id=v_actor;

  v_credit:=public.student_credit_minor(p_student_id);

  if p_amount_minor>v_credit then
    raise exception 'Refund of EGP % is more than the EGP % this student has in available credit. Money already committed to an obligation cannot be refunded, and a refund cannot take a student below zero credit.',
      to_char(p_amount_minor::numeric/100,'FM999999990D00'),
      to_char(v_credit::numeric/100,'FM999999990D00');
  end if;

  v_remaining:=p_amount_minor;
  for v_pay in
    select pay.id, public.payment_unallocated_minor(pay.id) as available
    from public.payments pay
    where pay.student_id=p_student_id and pay.status='confirmed'
    order by pay.payment_date, pay.created_at, pay.id
    for update
  loop
    exit when v_remaining<=0;
    if v_pay.available<=0 then continue; end if;
    v_take:=least(v_remaining,v_pay.available);
    insert into public.payment_refunds(payment_id,student_id,amount_minor,reason,recorded_by,recorded_by_name)
    values(v_pay.id,p_student_id,v_take,trim(p_reason),v_actor,coalesce(v_name,'System'))
    returning id into v_id;
    v_ids:=v_ids||v_id;
    v_remaining:=v_remaining-v_take;
  end loop;

  if v_remaining>0 then
    raise exception 'The refund could not be applied to this student''s available credit. No refund was recorded.';
  end if;

  v_after:=public.student_credit_minor(p_student_id);

  perform public.write_audit(
    'student_refund_recorded','student',p_student_id::text,trim(p_reason),
    jsonb_build_object('available_credit_minor',v_credit),
    jsonb_build_object('amount_minor',p_amount_minor,'available_credit_after_minor',v_after,'refund_ids',to_jsonb(v_ids))
  );

  return jsonb_build_object(
    'student_id',p_student_id,
    'amount_minor',p_amount_minor,
    'available_credit_before_minor',v_credit,
    'available_credit_after_minor',v_after,
    'refund_ids',to_jsonb(v_ids)
  );
end $function$;

CREATE OR REPLACE FUNCTION public.reinstate_obligation_waiver(p_waiver_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('waive_late_fees'); v_w public.obligation_waivers%rowtype; v_already bigint; v_id uuid;
begin
  if p_amount_minor is null or p_amount_minor<=0 or coalesce(trim(p_reason),'')='' then raise exception 'A positive reinstatement amount and reason are required'; end if;
  select * into v_w from public.obligation_waivers where id=p_waiver_id for update;
  if not found then raise exception 'Waiver not found'; end if;
  select coalesce(sum(amount_minor),0) into v_already from public.obligation_waiver_reinstatements where waiver_id=p_waiver_id;
  if p_amount_minor>v_w.amount_minor-v_already then raise exception 'Reinstatement exceeds the remaining waived amount'; end if;
  insert into public.obligation_waiver_reinstatements(waiver_id,amount_minor,reason,created_by) values(p_waiver_id,p_amount_minor,trim(p_reason),v_actor) returning id into v_id;
  perform public.write_audit('late_fee_waiver_reinstated','obligation_waiver',p_waiver_id::text,trim(p_reason),jsonb_build_object('reinstated_before_minor',v_already),jsonb_build_object('reinstated_now_minor',p_amount_minor,'reinstatement_id',v_id));
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.reject_payment_proof(p_proof_id uuid, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('reject_proofs'); v_proof public.payment_proofs%rowtype;
begin
 if p_reason is null or length(trim(p_reason))=0 then raise exception 'Rejection reason required'; end if;
 select * into v_proof from public.payment_proofs where id=p_proof_id for update;
 if not found or v_proof.status<>'pending' then raise exception 'Pending payment proof not found'; end if;
 update public.payment_proofs set status='rejected',reviewer_note=trim(p_reason),reviewed_by=v_actor,reviewed_at=now() where id=p_proof_id;
 perform public.write_audit('payment_proof_rejected','payment_proof',p_proof_id::text,trim(p_reason),jsonb_build_object('status','pending'),jsonb_build_object('status','rejected'));
end $function$;

CREATE OR REPLACE FUNCTION public.require_permission(p_permission text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := (select auth.uid());
begin
  if v_actor is null then
    raise exception 'Authentication required' using errcode='28000';
  end if;
  if not exists(select 1 from public.profiles p where p.id=v_actor and p.is_active) then
    raise exception 'Active account required' using errcode='42501';
  end if;
  if not public.has_permission(p_permission) then
    raise exception 'Permission denied: %',p_permission using errcode='42501';
  end if;
  return v_actor;
end
$function$;

CREATE OR REPLACE FUNCTION public.require_super_admin()
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid := (select auth.uid());
begin
 if v_actor is null or public.current_app_role() is distinct from 'super_admin'::public.app_role then
   raise exception 'Super Admin access required' using errcode='42501';
 end if;
 return v_actor;
end
$function$;

CREATE OR REPLACE FUNCTION public.reverse_confirmed_payment(p_payment_id uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('reverse_payments');
  v_payment public.payments%rowtype;
  v_reversal uuid;
  v_alloc record;
begin
  if p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Reversal reason required';
  end if;

  select * into v_payment
  from public.payments
  where id=p_payment_id
  for update;

  if not found or v_payment.status<>'confirmed' then
    raise exception 'Confirmed payment not found';
  end if;
  if exists(select 1 from public.payments where reverses_payment_id=p_payment_id) then
    raise exception 'Payment already reversed';
  end if;

  perform 1 from public.students where id=v_payment.student_id for update;

  insert into public.payments(
    student_id,status,amount_minor,payment_method,payment_reference,
    payment_date,notes,reverses_payment_id,recorded_by
  )
  values(
    v_payment.student_id,'reversal',-v_payment.amount_minor,v_payment.payment_method,
    v_payment.payment_reference,public.cairo_today(),'Reversal: '||trim(p_reason),v_payment.id,v_actor
  )
  returning id into v_reversal;

  for v_alloc in
    select a.id,a.obligation_id,
      a.amount_minor+coalesce((
        select sum(ra.amount_minor)
        from public.payment_allocations ra
        where ra.reverses_allocation_id=a.id
      ),0) as net_amount
    from public.payment_allocations a
    where a.payment_id=p_payment_id
    order by a.created_at,a.id
    for update
  loop
    if v_alloc.net_amount>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor,reverses_allocation_id)
      values(v_reversal,v_alloc.obligation_id,-v_alloc.net_amount,v_alloc.id);
    end if;
  end loop;

  perform public.write_audit(
    'payment_reversed','payment',p_payment_id::text,trim(p_reason),
    jsonb_build_object('amount_minor',v_payment.amount_minor),
    jsonb_build_object('reversal_payment_id',v_reversal,'reversed_amount_minor',v_payment.amount_minor)
  );
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  perform private.reconcile_student_late_fees(v_payment.student_id);
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  return v_reversal;
end
$function$;

CREATE OR REPLACE FUNCTION public.review_student_password_reset_request(p_request_id uuid, p_decision text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  if v_request.typed_email is not null and exists (select 1 from public.profiles p where lower(btrim(p.email))=lower(btrim(v_request.typed_email)) and p.is_active and p.role<>'student'::public.app_role) then raise exception 'This is a committee account. A super admin must reset it from Account management.'; end if; if v_request.typed_email is not null and v_actor=(select p.id from public.profiles p where lower(btrim(p.email))=lower(btrim(v_request.typed_email))) then raise exception 'You cannot approve your own password reset request.'; end if; select count(*)::integer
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

CREATE OR REPLACE FUNCTION public.round_is_billable_to_student(p_round_id uuid, p_student_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists(
    select 1
    from public.deposit_rounds r
    where r.id=p_round_id
      and (
        r.audience_mode='all'
        or exists(
          select 1 from public.deposit_round_audience_members m
          where m.round_id=r.id and m.student_id=p_student_id
        )
      )
  )
$function$;

CREATE OR REPLACE FUNCTION public.set_committee_role_permission(p_permission_key text, p_enabled boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_old boolean;
begin
 if not exists(select 1 from public.permission_catalog where permission_key=p_permission_key) then raise exception 'Unknown permission key'; end if;
 select is_enabled into v_old from public.role_permissions where role='committee_member' and permission_key=p_permission_key for update;
 insert into public.role_permissions(role,permission_key,is_enabled,updated_by,updated_at)
 values('committee_member',p_permission_key,p_enabled,v_actor,now())
 on conflict(role,permission_key) do update set is_enabled=excluded.is_enabled,updated_by=excluded.updated_by,updated_at=now();
 perform public.write_audit('committee_role_permission_changed','role_permission',p_permission_key,null,jsonb_build_object('is_enabled',v_old),jsonb_build_object('is_enabled',p_enabled));
end $function$;

CREATE OR REPLACE FUNCTION public.set_committee_user_permission(p_user_id uuid, p_permission_key text, p_enabled boolean, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_old boolean;
begin
 if p_reason is null or length(trim(p_reason))=0 then raise exception 'A reason is required'; end if;
 if not exists(select 1 from public.permission_catalog where permission_key=p_permission_key) then raise exception 'Unknown permission key'; end if;
 if not exists(select 1 from public.profiles where id=p_user_id and role='committee_member' and is_active) then raise exception 'Target must be an active committee account'; end if;
 select is_enabled into v_old from public.user_permission_overrides where user_id=p_user_id and permission_key=p_permission_key for update;
 insert into public.user_permission_overrides(user_id,permission_key,is_enabled,updated_by,reason,updated_at)
 values(p_user_id,p_permission_key,p_enabled,v_actor,trim(p_reason),now())
 on conflict(user_id,permission_key) do update set is_enabled=excluded.is_enabled,updated_by=excluded.updated_by,reason=excluded.reason,updated_at=now();
 perform public.write_audit('committee_user_permission_changed','user_permission_override',p_user_id::text,p_reason,
 jsonb_build_object('permission_key',p_permission_key,'is_enabled',v_old),jsonb_build_object('permission_key',p_permission_key,'is_enabled',p_enabled));
end $function$;

CREATE OR REPLACE FUNCTION public.set_global_deadline_extension(p_new_deadline date, p_reason text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_super_admin();
  v_old jsonb;
  v_prev date;
  v_count integer := 0;
  v_round record;
  v_round_ids uuid[] := '{}'::uuid[];
  v_student uuid;
begin
  if p_new_deadline is null or coalesce(trim(p_reason),'') = '' then
    raise exception 'A new deadline and reason are required';
  end if;

  select setting_value into v_old
  from public.settings
  where setting_key = 'global_deadline_extension_date'
  for update;

  v_prev := nullif(v_old #>> '{}', 'null')::date;

  for v_round in
    select id, due_at
    from public.deposit_rounds
    where is_active
    order by sequence_no
  loop
    if (v_prev is not null and v_round.due_at <= v_prev)
       or (v_prev is null and v_round.due_at < p_new_deadline) then
      update public.deposit_rounds
      set due_at = p_new_deadline, updated_at = now()
      where id = v_round.id;

      update public.obligations
      set due_at = p_new_deadline
      where deposit_round_id = v_round.id
        and obligation_type = 'instalment'
        and due_at is distinct from p_new_deadline;

      v_round_ids := v_round_ids || v_round.id;
      v_count := v_count + 1;
    end if;
  end loop;

  insert into public.settings(setting_key, setting_value, description, updated_by, updated_at)
  values ('global_deadline_extension_date', to_jsonb(p_new_deadline::text),
    'Global grace-through date. Late fees are not assessed through this date.', v_actor, now())
  on conflict (setting_key) do update
    set setting_value = excluded.setting_value,
        updated_by = excluded.updated_by,
        updated_at = now();

  perform public.write_audit(
    'global_deadline_extended', 'payment_schedule', p_new_deadline::text,
    trim(p_reason), coalesce(v_old, 'null'::jsonb), to_jsonb(p_new_deadline::text),
    null,
    jsonb_build_object(
      'rounds_updated', v_count,
      'previous_grace_date', v_prev,
      'moved_backward', (v_prev is not null and p_new_deadline < v_prev)
    )
  );

  -- Only a backward move needs reconciliation here: it is the case where fees
  -- have to come back. A forward move must not touch fees that already exist.
  if v_prev is not null and p_new_deadline < v_prev and cardinality(v_round_ids) > 0 then
    for v_student in
      select distinct o.student_id
      from public.obligations o
      where o.deposit_round_id = any(v_round_ids)
      order by 1
    loop
      perform private.reconcile_student_late_fees(v_student);
      perform public.allocate_student_credit_oldest_first_internal(v_student);
    end loop;
  end if;

  return v_count;
end
$function$;

CREATE OR REPLACE FUNCTION public.set_student_account_status(p_student_id uuid, p_is_active boolean, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('manage_student_accounts'); v_profile uuid; v_old boolean;
begin
 select profile_id,is_active into v_profile,v_old from public.students where id=p_student_id for update;
 if not found then raise exception 'Student not found'; end if;
 update public.students set is_active=p_is_active,updated_at=now() where id=p_student_id;
 if v_profile is not null then update public.profiles set is_active=p_is_active,updated_at=now() where id=v_profile; end if;
 perform public.write_audit('student_account_status_changed','student',p_student_id::text,coalesce(nullif(trim(p_reason),''),'Status changed'),jsonb_build_object('is_active',v_old),jsonb_build_object('is_active',p_is_active));
end $function$;

CREATE OR REPLACE FUNCTION public.set_student_portal_maintenance(p_enabled boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_role public.app_role;
  v_actor uuid := (select auth.uid());
  v_before boolean;
  v_after boolean := coalesce(p_enabled,false);
  v_now timestamptz := now();
begin
  -- Capability gate: the maintenance switch was reachable by any committee
  -- member through a role check alone, so one member could take the whole
  -- student portal offline with no capability to revoke.
  v_actor := public.require_permission('maintenance_switch');
  v_role := public.current_app_role();
  if exists (select 1 from public.impersonation_sessions s
             where s.admin_user_id=v_actor and s.ended_at is null) then
    raise exception 'Student portal maintenance cannot be changed during an impersonation session.';
  end if;

  select coalesce((s.setting_value #>> '{}')::boolean,false)
    into v_before
    from public.settings s
   where s.setting_key='student_portal_maintenance'
   for update;

  if not found then
    insert into public.settings(setting_key,setting_value,description,updated_by,updated_at)
    values ('student_portal_maintenance',to_jsonb(v_after),'Temporarily hide student portal pages; does not restrict direct API access.',v_actor,v_now);
  else
    update public.settings
       set setting_value=to_jsonb(v_after),updated_by=v_actor,updated_at=v_now
     where setting_key='student_portal_maintenance';
  end if;

  perform public.write_audit(
    'student_portal_maintenance_changed',
    'setting',
    'student_portal_maintenance',
    case when v_after then 'Student portal maintenance enabled' else 'Student portal maintenance disabled' end,
    jsonb_build_object('enabled',coalesce(v_before,false)),
    jsonb_build_object('enabled',v_after),
    null,
    jsonb_build_object('actor_role',v_role::text,'changed_at',v_now)
  );

  return jsonb_build_object('enabled',v_after,'updated_by',v_actor,'updated_at',v_now);
end
$function$;

CREATE OR REPLACE FUNCTION public.start_student_impersonation(p_student_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_super_admin(); v_session uuid;
begin
 if not exists(select 1 from public.students where id=p_student_id and is_active) then raise exception 'Active student not found'; end if;
 update public.impersonation_sessions set ended_at=now(),ended_reason='Replaced by new impersonation session' where admin_user_id=v_actor and ended_at is null;
 insert into public.impersonation_sessions(admin_user_id,student_id) values(v_actor,p_student_id) returning id into v_session;
 perform public.write_audit('student_impersonation_started','impersonation_session',v_session::text,null,null,jsonb_build_object('student_id',p_student_id));
 return v_session;
end $function$;

CREATE OR REPLACE FUNCTION public.student_available_credit()
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(sum(public.payment_unallocated_minor(pay.id)),0)::bigint
 from public.payments pay join public.students s on s.id=pay.student_id
 where s.profile_id=auth.uid() and pay.status='confirmed'
$function$;

CREATE OR REPLACE FUNCTION public.student_credit_minor(p_student_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(sum(public.payment_unallocated_minor(pay.id)),0)::bigint
 from public.payments pay
 where pay.student_id=p_student_id and pay.status='confirmed'
$function$;

CREATE OR REPLACE FUNCTION public.student_directory_rows()
 RETURNS TABLE(student_id uuid, full_name text, email text, student_number text, is_active boolean, profile_active boolean, net_paid_minor bigint, outstanding_minor bigint, has_obligations boolean, package_fee_minor bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not public.has_permission('view_students') then
    return;
  end if;
  return query
  select s.id, p.full_name, p.email, s.student_number, s.is_active, p.is_active,
    coalesce(pay.net_paid_minor,0)::bigint,
    coalesce(obl.outstanding_minor,0)::bigint,
    coalesce(obl.obligation_count,0) > 0,
    s.package_fee_minor
  from public.students s
  join public.profiles p on p.id = s.profile_id
  left join lateral (
    select sum(pm.amount_minor)::bigint as net_paid_minor
    from public.payments pm
    where pm.student_id = s.id and pm.status::text in ('confirmed','reversal')
  ) pay on true
  left join lateral (
    select count(*)::bigint as obligation_count,
           sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    where o.student_id = s.id
  ) obl on true;
end;
$function$;

CREATE OR REPLACE FUNCTION public.submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_student uuid:=public.current_student_id(); v_proof uuid;
begin
 if v_student is null then raise exception 'Student account required' using errcode='42501'; end if;
 if p_claimed_amount_minor is null or p_claimed_amount_minor<=0 or p_storage_path is null or length(trim(p_storage_path))=0 then raise exception 'Positive amount and proof file required'; end if;
 if split_part(p_storage_path,'/',1)<>v_student::text then raise exception 'Proof must be in student folder' using errcode='42501'; end if;
 insert into public.payment_proofs(student_id,claimed_amount_minor,storage_path,student_note) values(v_student,p_claimed_amount_minor,trim(p_storage_path),p_student_note) returning id into v_proof;
 perform public.write_audit('payment_proof_submitted','payment_proof',v_proof::text,null,null,jsonb_build_object('student_id',v_student,'claimed_amount_minor',p_claimed_amount_minor));
 return v_proof;
end $function$;

CREATE OR REPLACE FUNCTION public.submit_student_password_reset_request(p_student_number text, p_typed_name text, p_pressed_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_request_id uuid;
begin
  if p_student_number is null
     or length(btrim(p_student_number)) not between 1 and 64
     or p_typed_name is null
     or length(btrim(p_typed_name)) not between 1 and 160 then
    raise exception 'Enter your student number and name';
  end if;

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

CREATE OR REPLACE FUNCTION public.submit_student_password_reset_request_by_email(p_email text, p_typed_name text, p_pressed_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

CREATE OR REPLACE FUNCTION public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('waive_late_fees');
 v_ob public.obligations%rowtype; v_outstanding bigint; v_allocated bigint;
 v_release bigint; v_take bigint; v_waiver uuid; v_alloc record;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_reason is null or length(trim(p_reason))=0 then raise exception 'Positive waiver and reason required'; end if;
 select * into v_ob from public.obligations where id=p_obligation_id for update;
 if not found or v_ob.obligation_type<>'late_fee' then raise exception 'Only late-fee obligations can be waived'; end if;
 v_outstanding:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint into v_allocated from public.payment_allocations a join public.payments p on p.id=a.payment_id where a.obligation_id=p_obligation_id and p.status::text in ('confirmed','reversal');
 if p_amount_minor>v_outstanding+v_allocated then raise exception 'Waiver exceeds the remaining late-fee amount'; end if;
 v_release:=least(p_amount_minor,v_allocated);
 for v_alloc in
  select a.id,a.amount_minor from public.payment_allocations a join public.payments p on p.id=a.payment_id
  where a.obligation_id=p_obligation_id and p.status='confirmed'
  order by p.payment_date desc,p.created_at desc,a.id desc for update of a
 loop
  exit when v_release<=0;
  v_take:=least(v_release,v_alloc.amount_minor);
  if v_take=v_alloc.amount_minor then delete from public.payment_allocations where id=v_alloc.id;
  else update public.payment_allocations set amount_minor=amount_minor-v_take where id=v_alloc.id; end if;
  v_release:=v_release-v_take;
 end loop;
 if v_release>0 then raise exception 'Could not safely release the allocated portion of this late fee'; end if;
 insert into public.obligation_waivers(obligation_id,amount_minor,reason,created_by) values(p_obligation_id,p_amount_minor,trim(p_reason),v_actor) returning id into v_waiver;
 perform public.write_audit('late_fee_waived','obligation_waiver',v_waiver::text,trim(p_reason),
  jsonb_build_object('obligation_id',p_obligation_id,'outstanding_before_minor',v_outstanding,'allocated_released_minor',least(p_amount_minor,v_allocated)),
  jsonb_build_object('amount_minor',p_amount_minor,'outstanding_after_minor',public.obligation_outstanding_minor(p_obligation_id),'credit_restored_minor',least(p_amount_minor,v_allocated)));
 if least(p_amount_minor,v_allocated)>0 then
  perform public.allocate_student_credit_oldest_first_internal(v_ob.student_id);
 end if;
 return v_waiver;
end $function$;

CREATE OR REPLACE FUNCTION public.write_audit(p_action_key text, p_entity_type text, p_entity_id text, p_reason text DEFAULT NULL::text, p_before jsonb DEFAULT NULL::jsonb, p_after jsonb DEFAULT NULL::jsonb, p_impersonated_student_id uuid DEFAULT NULL::uuid, p_metadata jsonb DEFAULT '{}'::jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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


-- ---------------------------------------------------------------- views
create view public.student_financial_directory with (security_invoker=true) as
 SELECT s.id AS student_id,
    p.full_name,
    p.email,
    s.student_number,
    s.is_active,
    p.is_active AS profile_active,
    COALESCE(pay.net_paid_minor, 0::bigint) AS net_paid_minor,
    COALESCE(obl.outstanding_minor, 0::bigint) AS outstanding_minor,
    COALESCE(obl.obligation_count, 0::bigint) > 0 AS has_obligations,
    s.package_fee_minor
   FROM students s
     JOIN profiles p ON p.id = s.profile_id
     LEFT JOIN LATERAL ( SELECT (COALESCE(sum(pm.amount_minor) FILTER (WHERE pm.status::text = ANY (ARRAY['confirmed'::text, 'reversal'::text])), 0::numeric) - COALESCE(( SELECT sum(r.amount_minor) AS sum
                   FROM payment_refunds r
                  WHERE r.student_id = s.id), 0::numeric))::bigint AS net_paid_minor
           FROM payments pm
          WHERE pm.student_id = s.id) pay ON true
     LEFT JOIN LATERAL ( SELECT count(*) AS obligation_count,
            sum(obligation_outstanding_minor(o.id))::bigint AS outstanding_minor
           FROM obligations o
          WHERE o.student_id = s.id) obl ON true;

-- ---------------------------------------------------------------- triggers
CREATE TRIGGER obligations_enforce_round_audience BEFORE INSERT ON public.obligations FOR EACH ROW EXECUTE FUNCTION enforce_round_audience_on_obligation_insert();
CREATE TRIGGER trg_lock_active_students_before_round_insert BEFORE INSERT ON public.deposit_rounds FOR EACH ROW EXECUTE FUNCTION lock_active_students_before_round_insert();
CREATE TRIGGER obligations_auto_allocate_student_credit AFTER INSERT ON public.obligations FOR EACH ROW EXECUTE FUNCTION auto_allocate_student_credit_after_obligation_insert();
CREATE TRIGGER sync_round_audience_on_obligation_delete BEFORE DELETE ON public.obligations FOR EACH ROW EXECUTE FUNCTION private.remove_round_audience_member_on_obligation_delete();
CREATE TRIGGER payment_refunds_block_reversal BEFORE INSERT ON public.payments FOR EACH ROW EXECUTE FUNCTION prevent_reversal_of_refunded_payment();

-- ---------------------------------------------------------------- row level security
alter table public.profiles enable row level security;
alter table public.students enable row level security;
alter table public.permission_catalog enable row level security;
alter table public.role_permissions enable row level security;
alter table public.user_permission_overrides enable row level security;
alter table public.obligation_waivers enable row level security;
alter table public.payments enable row level security;
alter table public.payment_allocations enable row level security;
alter table public.settings enable row level security;
alter table public.impersonation_sessions enable row level security;
alter table public.deposit_rounds enable row level security;
alter table public.audit_logs enable row level security;
alter table public.payment_proofs enable row level security;
alter table public.obligation_waiver_reinstatements enable row level security;
alter table public.obligations enable row level security;
alter table public.deposit_round_audience_members enable row level security;
alter table public.student_password_reset_requests enable row level security;
alter table public.payment_refunds enable row level security;

-- ---------------------------------------------------------------- policies
create policy profiles_read_self_or_admin on public.profiles as permissive for select to PUBLIC using (((id = ( SELECT auth.uid() AS uid)) OR has_permission('manage_student_accounts'::text) OR has_permission('manage_committee_accounts'::text)));
create policy profiles_read_students_for_viewers on public.profiles as permissive for select to PUBLIC using ((has_permission('view_students'::text) AND (EXISTS ( SELECT 1
   FROM students s
  WHERE (s.profile_id = profiles.id)))));
create policy students_read_scoped on public.students as permissive for select to authenticated using (((id = ( SELECT current_student_id() AS current_student_id)) OR has_permission('view_students'::text)));
create policy permission_catalog_read on public.permission_catalog as permissive for select to authenticated using (true);
create policy role_permissions_read_admin on public.role_permissions as permissive for select to PUBLIC using (((current_app_role() = 'super_admin'::app_role) OR has_permission('manage_committee_accounts'::text)));
create policy user_permission_overrides_read_admin on public.user_permission_overrides as permissive for select to PUBLIC using (((current_app_role() = 'super_admin'::app_role) OR has_permission('manage_committee_accounts'::text)));
create policy waivers_read_scoped on public.obligation_waivers as permissive for select to PUBLIC using (((EXISTS ( SELECT 1
   FROM obligations o
  WHERE ((o.id = obligation_waivers.obligation_id) AND (o.student_id = ( SELECT current_student_id() AS current_student_id))))) OR has_permission('view_financial_records'::text)));
create policy payments_read_scoped on public.payments as permissive for select to PUBLIC using (((student_id = ( SELECT current_student_id() AS current_student_id)) OR has_permission('view_financial_records'::text)));
create policy allocations_read_scoped on public.payment_allocations as permissive for select to PUBLIC using (((EXISTS ( SELECT 1
   FROM obligations o
  WHERE ((o.id = payment_allocations.obligation_id) AND (o.student_id = ( SELECT current_student_id() AS current_student_id))))) OR has_permission('view_financial_records'::text)));
create policy settings_read_authenticated on public.settings as permissive for select to authenticated using ((current_app_role() = ANY (ARRAY['student'::app_role, 'committee_member'::app_role, 'super_admin'::app_role])));
create policy impersonation_read_admin on public.impersonation_sessions as permissive for select to PUBLIC using ((current_app_role() = 'super_admin'::app_role));
create policy deposit_rounds_read_authenticated on public.deposit_rounds as permissive for select to authenticated using ((current_app_role() = ANY (ARRAY['student'::app_role, 'committee_member'::app_role, 'super_admin'::app_role])));
create policy audit_logs_read_with_capability on public.audit_logs as permissive for select to authenticated using (has_permission('view_audit_log'::text));
create policy proofs_read_scoped on public.payment_proofs as permissive for select to PUBLIC using (((student_id = ( SELECT current_student_id() AS current_student_id)) OR has_permission('view_proofs'::text)));
create policy obligations_read_scoped on public.obligations as permissive for select to PUBLIC using (((student_id = ( SELECT current_student_id() AS current_student_id)) OR has_permission('view_financial_records'::text)));
create policy student_password_reset_requests_committee_read on public.student_password_reset_requests as permissive for select to authenticated using (has_permission('view_students'::text));
create policy payment_refunds_committee_read on public.payment_refunds as permissive for select to authenticated using (has_permission('view_financial_records'::text));
create policy payment_refunds_student_read on public.payment_refunds as permissive for select to authenticated using ((EXISTS ( SELECT 1
   FROM students s
  WHERE ((s.id = payment_refunds.student_id) AND (s.profile_id = auth.uid())))));

-- ---------------------------------------------------------------- grants
revoke all on table public.profiles from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.profiles to authenticated;
grant delete, insert, references, select, trigger, truncate, update on table public.profiles to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.profiles to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.profiles to service_role
revoke all on table public.students from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.students to authenticated;
grant delete, insert, references, select, trigger, truncate, update on table public.students to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.students to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.students to service_role
revoke all on table public.permission_catalog from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.permission_catalog to authenticated;
grant references, trigger, truncate on table public.permission_catalog to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.permission_catalog to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.permission_catalog to service_role
revoke all on sequence public.audit_logs_id_seq from public, anon, authenticated, service_role;
grant select on sequence public.audit_logs_id_seq to authenticated;
revoke all on table public.role_permissions from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.role_permissions to authenticated;
grant references, trigger, truncate on table public.role_permissions to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.role_permissions to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.role_permissions to service_role
revoke all on table public.user_permission_overrides from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.user_permission_overrides to authenticated;
grant references, trigger, truncate on table public.user_permission_overrides to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.user_permission_overrides to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.user_permission_overrides to service_role
revoke all on table public.obligation_waivers from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.obligation_waivers to authenticated;
grant references, trigger, truncate on table public.obligation_waivers to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligation_waivers to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligation_waivers to service_role
revoke all on table public.payments from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.payments to authenticated;
grant references, trigger, truncate on table public.payments to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.payments to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.payments to service_role
revoke all on table public.payment_allocations from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.payment_allocations to authenticated;
grant references, trigger, truncate on table public.payment_allocations to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.payment_allocations to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.payment_allocations to service_role
revoke all on table public.settings from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.settings to authenticated;
grant references, trigger, truncate on table public.settings to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.settings to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.settings to service_role
revoke all on table public.impersonation_sessions from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.impersonation_sessions to authenticated;
grant references, trigger, truncate on table public.impersonation_sessions to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.impersonation_sessions to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.impersonation_sessions to service_role
revoke all on table public.deposit_rounds from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.deposit_rounds to authenticated;
grant references, select, trigger, truncate on table public.deposit_rounds to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.deposit_rounds to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.deposit_rounds to service_role
revoke all on table public.audit_logs from public, anon, authenticated, service_role;
grant references, select, trigger on table public.audit_logs to authenticated;
grant delete, insert, references, select, trigger, truncate, update on table public.audit_logs to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.audit_logs to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.audit_logs to service_role
revoke all on table public.payment_proofs from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.payment_proofs to authenticated;
grant references, trigger, truncate on table public.payment_proofs to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.payment_proofs to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.payment_proofs to service_role
revoke all on table public.obligation_waiver_reinstatements from public, anon, authenticated, service_role;
grant references, trigger, truncate on table public.obligation_waiver_reinstatements to anon;
grant references, trigger, truncate on table public.obligation_waiver_reinstatements to authenticated;
grant references, trigger, truncate on table public.obligation_waiver_reinstatements to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligation_waiver_reinstatements to anon
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligation_waiver_reinstatements to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligation_waiver_reinstatements to service_role
revoke all on table public.obligations from public, anon, authenticated, service_role;
grant references, select, trigger, truncate on table public.obligations to authenticated;
grant delete, insert, references, select, trigger, truncate on table public.obligations to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligations to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.obligations to service_role
revoke all on table public.deposit_round_audience_members from public, anon, authenticated, service_role;
grant references, trigger, truncate on table public.deposit_round_audience_members to anon;
grant references, trigger, truncate on table public.deposit_round_audience_members to authenticated;
grant references, trigger, truncate on table public.deposit_round_audience_members to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.deposit_round_audience_members to anon
-- live also grants MAINTAIN (PostgreSQL 17) on public.deposit_round_audience_members to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.deposit_round_audience_members to service_role
revoke all on table public.student_password_reset_requests from public, anon, authenticated, service_role;
grant references, select, trigger, truncate, update on table public.student_password_reset_requests to service_role;
grant select on table public.student_password_reset_requests to authenticated;
-- live also grants MAINTAIN (PostgreSQL 17) on public.student_password_reset_requests to service_role
revoke all on table public.payment_refunds from public, anon, authenticated, service_role;
grant references, trigger, truncate on table public.payment_refunds to service_role;
grant select on table public.payment_refunds to authenticated;
-- live also grants MAINTAIN (PostgreSQL 17) on public.payment_refunds to service_role
revoke all on view public.student_financial_directory from public, anon, authenticated, service_role;
grant references, trigger, truncate on view public.student_financial_directory to anon;
grant references, select, trigger, truncate on view public.student_financial_directory to authenticated;
grant references, trigger, truncate on view public.student_financial_directory to service_role;
-- live also grants MAINTAIN (PostgreSQL 17) on public.student_financial_directory to anon
-- live also grants MAINTAIN (PostgreSQL 17) on public.student_financial_directory to authenticated
-- live also grants MAINTAIN (PostgreSQL 17) on public.student_financial_directory to service_role
revoke all on function private.reconcile_student_late_fees(p_student_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.admin_add_student_extra_charge(p_student_id uuid, p_description text, p_amount_minor bigint, p_due_at date, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_add_student_extra_charge(p_student_id uuid, p_description text, p_amount_minor bigint, p_due_at date, p_reason text) to authenticated;
revoke all on function public.admin_begin_committee_account_deletion(p_user_id uuid, p_confirm_name text, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_begin_committee_account_deletion(p_user_id uuid, p_confirm_name text, p_reason text) to authenticated;
revoke all on function public.admin_begin_student_deletion(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_begin_student_deletion(p_student_id uuid) to authenticated;
grant execute on function public.admin_begin_student_deletion(p_student_id uuid) to service_role;
revoke all on function public.admin_delete_deposit_round(p_round_id uuid, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_delete_deposit_round(p_round_id uuid, p_reason text) to authenticated;
revoke all on function public.admin_delete_unused_account(p_user_id uuid, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_delete_unused_account(p_user_id uuid, p_reason text) to authenticated;
revoke all on function public.admin_export_financial_data() from public, anon, authenticated, service_role;
grant execute on function public.admin_export_financial_data() to authenticated;
revoke all on function public.admin_export_recorder_names() from public, anon, authenticated, service_role;
grant execute on function public.admin_export_recorder_names() to authenticated;
revoke all on function public.admin_get_deposit_round_audience(p_round_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_deposit_round_audience(p_round_id uuid) to authenticated;
revoke all on function public.admin_get_impersonated_student_portal_data() from public, anon, authenticated, service_role;
grant execute on function public.admin_get_impersonated_student_portal_data() to authenticated;
revoke all on function public.admin_get_student_dossier(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_get_student_dossier(p_student_id uuid) to authenticated;
revoke all on function public.admin_get_student_financial_snapshot(p_student_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.admin_remove_student_obligation(p_obligation_id uuid, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_remove_student_obligation(p_obligation_id uuid, p_reason text) to authenticated;
revoke all on function public.admin_reset_committee_password(p_profile_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_reset_committee_password(p_profile_id uuid) to authenticated;
revoke all on function public.admin_revoke_user_sessions(p_user_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_revoke_user_sessions(p_user_id uuid) to authenticated;
revoke all on function public.admin_student_refunds(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_student_refunds(p_student_id uuid) to authenticated;
revoke all on function public.admin_submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text) from public, anon, authenticated, service_role;
grant execute on function public.admin_submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text) to authenticated;
revoke all on function public.admin_update_deposit_round_audience(p_round_id uuid, p_audience_mode text, p_student_ids uuid[], p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_update_deposit_round_audience(p_round_id uuid, p_audience_mode text, p_student_ids uuid[], p_reason text) to authenticated;
revoke all on function public.admin_update_student_extra_charge_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_update_student_extra_charge_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text) to authenticated;
revoke all on function public.admin_update_student_obligation_due_date(p_student_id uuid, p_obligation_id uuid, p_due_at date, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.admin_update_student_obligation_due_date(p_student_id uuid, p_obligation_id uuid, p_due_at date, p_reason text) to authenticated;
revoke all on function public.allocate_payment_oldest_first_internal(p_payment_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.allocate_student_credit_oldest_first_internal(p_student_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.assess_late_fees(p_as_of_date date) from public, anon, authenticated, service_role;
grant execute on function public.assess_late_fees(p_as_of_date date) to authenticated;
revoke all on function public.assess_student_late_fee(p_student_id uuid, p_parent_obligation_id uuid, p_as_of_date date) from public, anon, authenticated, service_role;
grant execute on function public.assess_student_late_fee(p_student_id uuid, p_parent_obligation_id uuid, p_as_of_date date) to authenticated;
revoke all on function public.auto_allocate_student_credit_after_obligation_insert() from public, anon, authenticated, service_role;
revoke all on function public.cairo_today() from public, anon, authenticated, service_role;
revoke all on function public.claim_initial_super_admin() from public, anon, authenticated, service_role;
revoke all on function public.clear_committee_user_permission_override(p_user_id uuid, p_permission_key text, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.clear_committee_user_permission_override(p_user_id uuid, p_permission_key text, p_reason text) to authenticated;
revoke all on function public.complete_password_change() from public, anon, authenticated, service_role;
grant execute on function public.complete_password_change() to authenticated;
revoke all on function public.create_deposit_round(p_name text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_description text, p_sequence_no integer, p_allow_over_package_fee boolean, p_audience_mode text, p_student_ids uuid[], p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.create_deposit_round(p_name text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_description text, p_sequence_no integer, p_allow_over_package_fee boolean, p_audience_mode text, p_student_ids uuid[], p_reason text) to authenticated;
revoke all on function public.current_app_role() from public, anon, authenticated, service_role;
grant execute on function public.current_app_role() to authenticated;
revoke all on function public.current_impersonated_student_id() from public, anon, authenticated, service_role;
grant execute on function public.current_impersonated_student_id() to authenticated;
revoke all on function public.current_student_id() from public, anon, authenticated, service_role;
grant execute on function public.current_student_id() to authenticated;
revoke all on function public.edit_deposit_round(p_round_id uuid, p_name text, p_description text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.edit_deposit_round(p_round_id uuid, p_name text, p_description text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_reason text) to authenticated;
revoke all on function public.end_student_impersonation(p_session_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.end_student_impersonation(p_session_id uuid) to authenticated;
revoke all on function public.get_student_financial_snapshot(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.get_student_financial_snapshot(p_student_id uuid) to authenticated;
revoke all on function public.get_student_money_ledger(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.get_student_money_ledger(p_student_id uuid) to authenticated;
revoke all on function public.has_permission(required_permission text) from public, anon, authenticated, service_role;
grant execute on function public.has_permission(required_permission text) to authenticated;
revoke all on function public.list_student_password_reset_requests() from public, anon, authenticated, service_role;
grant execute on function public.list_student_password_reset_requests() to authenticated;
revoke all on function public.lock_active_students_before_round_insert() from public, anon, authenticated, service_role;
revoke all on function public.obligation_outstanding_minor(p_obligation_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.obligation_outstanding_minor(p_obligation_id uuid) to authenticated;
revoke all on function public.payment_unallocated_minor(p_payment_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.prevent_reversal_of_refunded_payment() from public, anon, authenticated, service_role;
revoke all on function public.preview_late_fee_assessment(p_as_of_date date) from public, anon, authenticated, service_role;
grant execute on function public.preview_late_fee_assessment(p_as_of_date date) to authenticated;
revoke all on function public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date, p_payment_reference text, p_notes text) from public, anon, authenticated, service_role;
grant execute on function public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date, p_payment_reference text, p_notes text) to authenticated;
revoke all on function public.record_payment_refund(p_student_id uuid, p_amount_minor bigint, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.record_payment_refund(p_student_id uuid, p_amount_minor bigint, p_reason text) to authenticated;
revoke all on function public.reinstate_obligation_waiver(p_waiver_id uuid, p_amount_minor bigint, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.reinstate_obligation_waiver(p_waiver_id uuid, p_amount_minor bigint, p_reason text) to authenticated;
revoke all on function public.reject_payment_proof(p_proof_id uuid, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.reject_payment_proof(p_proof_id uuid, p_reason text) to authenticated;
revoke all on function public.require_permission(p_permission text) from public, anon, authenticated, service_role;
revoke all on function public.require_super_admin() from public, anon, authenticated, service_role;
revoke all on function public.reverse_confirmed_payment(p_payment_id uuid, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.reverse_confirmed_payment(p_payment_id uuid, p_reason text) to authenticated;
revoke all on function public.review_student_password_reset_request(p_request_id uuid, p_decision text) from public, anon, authenticated, service_role;
grant execute on function public.review_student_password_reset_request(p_request_id uuid, p_decision text) to authenticated;
revoke all on function public.round_is_billable_to_student(p_round_id uuid, p_student_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.set_committee_role_permission(p_permission_key text, p_enabled boolean) from public, anon, authenticated, service_role;
grant execute on function public.set_committee_role_permission(p_permission_key text, p_enabled boolean) to authenticated;
revoke all on function public.set_committee_user_permission(p_user_id uuid, p_permission_key text, p_enabled boolean, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.set_committee_user_permission(p_user_id uuid, p_permission_key text, p_enabled boolean, p_reason text) to authenticated;
revoke all on function public.set_global_deadline_extension(p_new_deadline date, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.set_global_deadline_extension(p_new_deadline date, p_reason text) to authenticated;
revoke all on function public.set_student_account_status(p_student_id uuid, p_is_active boolean, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.set_student_account_status(p_student_id uuid, p_is_active boolean, p_reason text) to authenticated;
revoke all on function public.set_student_portal_maintenance(p_enabled boolean) from public, anon, authenticated, service_role;
grant execute on function public.set_student_portal_maintenance(p_enabled boolean) to authenticated;
revoke all on function public.start_student_impersonation(p_student_id uuid) from public, anon, authenticated, service_role;
grant execute on function public.start_student_impersonation(p_student_id uuid) to authenticated;
revoke all on function public.student_available_credit() from public, anon, authenticated, service_role;
grant execute on function public.student_available_credit() to authenticated;
revoke all on function public.student_credit_minor(p_student_id uuid) from public, anon, authenticated, service_role;
revoke all on function public.student_directory_rows() from public, anon, authenticated, service_role;
grant execute on function public.student_directory_rows() to PUBLIC;
grant execute on function public.student_directory_rows() to authenticated;
revoke all on function public.submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text) from public, anon, authenticated, service_role;
grant execute on function public.submit_payment_proof(p_claimed_amount_minor bigint, p_storage_path text, p_student_note text) to authenticated;
revoke all on function public.submit_student_password_reset_request(p_student_number text, p_typed_name text, p_pressed_at timestamp with time zone) from public, anon, authenticated, service_role;
grant execute on function public.submit_student_password_reset_request(p_student_number text, p_typed_name text, p_pressed_at timestamp with time zone) to anon;
grant execute on function public.submit_student_password_reset_request(p_student_number text, p_typed_name text, p_pressed_at timestamp with time zone) to authenticated;
revoke all on function public.submit_student_password_reset_request_by_email(p_email text, p_typed_name text, p_pressed_at timestamp with time zone) from public, anon, authenticated, service_role;
grant execute on function public.submit_student_password_reset_request_by_email(p_email text, p_typed_name text, p_pressed_at timestamp with time zone) to anon;
grant execute on function public.submit_student_password_reset_request_by_email(p_email text, p_typed_name text, p_pressed_at timestamp with time zone) to authenticated;
revoke all on function public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text) from public, anon, authenticated, service_role;
grant execute on function public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text) to authenticated;
revoke all on function public.write_audit(p_action_key text, p_entity_type text, p_entity_id text, p_reason text, p_before jsonb, p_after jsonb, p_impersonated_student_id uuid, p_metadata jsonb) from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------- reference rows
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Assess late fees', true, 'add_late_fees') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Approve submitted payment proofs', true, 'approve_proofs') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Create deposit rounds and obligations', true, 'create_deposit_rounds') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Permanently delete a committee login while retaining financial and audit history.', true, 'delete_committee_accounts') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Delete a deposit round and return its allocations to student credit.', true, 'delete_deposit_rounds') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Permanently delete a student account and its attached records.', true, 'delete_students') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Edit the amount of an individual extra charge.', true, 'edit_extra_charge_amount') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Change the amount of an instalment obligation.', true, 'edit_obligation_amount') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Edit deposit round details, including amounts where allocation rules permit, and future payment schedule settings.', true, 'edit_payment_schedule') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Change which students a deposit round applies to.', true, 'edit_round_audience') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Download the Excel workbook, the CSV exports and the proof archive.', true, 'export_financial_data') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Take the student portal offline and bring it back online.', true, 'maintenance_switch') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Create a committee login. Enforced by the account-creation function through this capability.', true, 'manage_committee_accounts') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Approve or reject a student password reset request and issue its single-use link.', true, 'manage_password_reset_requests') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Create, edit and deactivate student accounts', true, 'manage_student_accounts') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Record confirmed payments', true, 'record_payments') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Issue an exact-amount refund from available student credit. Reserved until a refund action is implemented.', true, 'refund_student_credit') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Reject submitted payment proofs', true, 'reject_proofs') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Remove an extra charge or other student obligation and reconcile released credit.', true, 'remove_student_obligations') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Reverse confirmed payments', true, 'reverse_payments') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Read the portal audit log.', true, 'view_audit_log') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('View student financial records', true, 'view_financial_records') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('View private payment proof files', true, 'view_proofs') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('View financial reports', true, 'view_reports') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Read the committee statement page.', true, 'view_statement') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('View student directory and profiles', false, 'view_students') on conflict do nothing;
insert into public.permission_catalog (description, is_sensitive, permission_key) values ('Waive all or part of late fees', true, 'waive_late_fees') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'add_late_fees') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'approve_proofs') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'create_deposit_rounds') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'delete_committee_accounts') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, '58103848-0f03-40a8-95db-634dd23cdf57', 'delete_deposit_rounds') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'delete_students') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'edit_extra_charge_amount') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'edit_obligation_amount') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'edit_payment_schedule') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'edit_round_audience') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'maintenance_switch') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'manage_committee_accounts') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, '58103848-0f03-40a8-95db-634dd23cdf57', 'manage_password_reset_requests') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'manage_student_accounts') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, '58103848-0f03-40a8-95db-634dd23cdf57', 'record_payments') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'refund_student_credit') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'reject_proofs') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'remove_student_obligations') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'reverse_payments') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, '58103848-0f03-40a8-95db-634dd23cdf57', 'view_audit_log') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'view_financial_records') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'view_proofs') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, '58103848-0f03-40a8-95db-634dd23cdf57', 'view_reports') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', false, null, 'view_statement') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, '58103848-0f03-40a8-95db-634dd23cdf57', 'view_students') on conflict do nothing;
insert into public.role_permissions (role, is_enabled, updated_by, permission_key) values ('committee_member', true, null, 'waive_late_fees') on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Require explicit Super Admin override to exceed package fee', 'allow_schedule_over_package_fee', false) on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Portal currency', 'currency', 'EGP') on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Global grace-through date. Late fees are not assessed through this date.', 'global_deadline_extension_date', '2026-12-01') on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values (null, 'instapay_payment_url', 'https://ipn.eg/S/philo.farid/instapay/534x1Z') on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values (null, 'instapay_qr_path', 'payment-assets/instapay-qr.jpg') on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Whether automated late-fee assessment is enabled', 'late_fee_enabled', true) on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Default package fee in piastres', 'package_fee_minor', 850000) on conflict do nothing;
insert into public.settings (description, setting_key, setting_value) values ('Temporarily hide student portal pages; does not restrict direct API access.', 'student_portal_maintenance', false) on conflict do nothing;

-- ===========================================================================
-- APPENDIX: every migration applied after this dump
-- ===========================================================================
--
-- The dump above was captured after 20261230150500 was applied and before
-- 20261230151000, so on its own it describes a database that is a few hours
-- older than production. Everything from 20261230151000 onward is replayed
-- below, in the order it ran, so that applying this one file to an empty
-- project reproduces the schema that is actually running.
--
-- These are the same files that live in supabase/migrations/. They are copied
-- here, not referenced, because a fresh project applies this file only.
--
-- Do not run this appendix against production: each block carries the guard it
-- shipped with, and those guards refuse to run twice.


-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230151000_scope_student_money_reads_and_throttle_password_resets.sql
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230151500_money_advisory_lock_before_row_locks.sql
-- ---------------------------------------------------------------------------
-- 20261230151500_money_advisory_lock_before_row_locks.sql
--
-- Defect: two admins acting at the same time could deadlock. The payment path
-- locked the student row first and only took the per-student money advisory
-- lock later (inside reconcile / allocate), while obligation removal took the
-- advisory lock first and the student row second. Opposite orders on the same
-- two resources is a deadlock.
--
-- This migration fixes the order rather than adding retries: one canonical
-- order, taken by every money writer it owns.
--
--   1. public.lock_student_money(student_id) - the per-student advisory lock
--      hashtextextended(student_id::text, 20261229), the same key the live code
--      already uses everywhere.
--   2. Only then any row lock: student row, payment row, proof row, obligation
--      row, allocation row.
--
-- Functions changed to take the advisory lock before their first row lock:
--   record_confirmed_payment, approve_payment_proof, reverse_confirmed_payment,
--   record_payment_refund, waive_obligation_amount,
--   allocate_payment_oldest_first_internal,
--   admin_update_student_obligation_due_date.
-- admin_begin_student_deletion already took it first in the earlier deletion
-- migration; allocate_student_credit_oldest_first_internal,
-- admin_remove_student_obligation, get_student_money_ledger,
-- create_deposit_round, admin_update_deposit_round_audience and
-- admin_delete_deposit_round already lock the advisory key first.
--
-- approve_payment_proof, reverse_confirmed_payment, waive_obligation_amount and
-- allocate_payment_oldest_first_internal learn the student id with a plain read
-- before locking anything, then take the advisory lock, then re-read the row
-- FOR UPDATE, so the locked read and every check after it are unchanged.
--
-- Every function body below is the live production definition (captured
-- 2026-12-30) with the lock statement added and nothing else.
--
-- Existing data: no row is rewritten and no result changes. The only difference
-- is the order in which two concurrent transactions queue.

-- Guard: every body below was copied from the live production definition
-- captured 2026-12-30 14:41 EET. If any of those functions has been rewritten
-- since (another lane is editing this database), stop instead of silently
-- reverting the newer body.
do $guard$
declare
  v_checks text[][]:=array[
    ['public.record_confirmed_payment(uuid,bigint,payment_method,date,text,text)','perform 1 from public.students where id=p_student_id for update;'],
    ['public.allocate_payment_oldest_first_internal(uuid)','where id=p_payment_id and status=''confirmed'''],
    ['public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)','select * into v_proof from public.payment_proofs where id=p_proof_id for update;'],
    ['public.reverse_confirmed_payment(uuid,text)','if exists(select 1 from public.payments where reverses_payment_id=p_payment_id) then'],
    ['public.record_payment_refund(uuid,bigint,text)','v_credit:=public.student_credit_minor(p_student_id);'],
    ['public.waive_obligation_amount(uuid,bigint,text)','if not found or v_ob.obligation_type<>''late_fee'' then'],
    ['public.admin_update_student_obligation_due_date(uuid,uuid,date,text)','select due_at into v_old from public.obligations']
  ];
  i integer;
begin
  for i in 1..array_length(v_checks,1) loop
    if position(v_checks[i][2] in pg_get_functiondef(v_checks[i][1]::regprocedure))=0 then
      raise exception 'Migration written against a live body that has changed since: %', v_checks[i][1];
    end if;
  end loop;
end $guard$;

create or replace function public.lock_student_money(p_student_id uuid)
returns void
language plpgsql
security definer
set search_path=''
as $function$
begin
  if p_student_id is null then
    return;
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text,20261229));
end
$function$;

revoke all on function public.lock_student_money(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- record_confirmed_payment
-- ---------------------------------------------------------------------------
create or replace function public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date DEFAULT CURRENT_DATE, p_payment_reference text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('record_payments'); v_payment uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_student_id is null then raise exception 'Student and positive payment amount required'; end if;
 perform public.lock_student_money(p_student_id);
 perform 1 from public.students where id=p_student_id for update;
 if not found then raise exception 'Student not found'; end if;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(p_student_id,'confirmed',p_amount_minor,p_payment_method,p_payment_reference,coalesce(p_payment_date,current_date),p_notes,v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 perform public.write_audit('confirmed_payment_recorded','payment',v_payment::text,null,null,
  jsonb_build_object('student_id',p_student_id,'amount_minor',p_amount_minor,'payment_method',p_payment_method,'payment_date',coalesce(p_payment_date,current_date)));
 perform private.reconcile_student_late_fees(p_student_id);
 return v_payment;
end
$function$;

-- ---------------------------------------------------------------------------
-- allocate_payment_oldest_first_internal
-- ---------------------------------------------------------------------------
create or replace function public.allocate_payment_oldest_first_internal(p_payment_id uuid)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_student_id uuid;
  v_remaining bigint;
  v_oid uuid;
  v_alloc bigint;
  v_total bigint:=0;
begin
  select student_id into v_student_id
  from public.payments
  where id=p_payment_id;
  if v_student_id is null then raise exception 'Confirmed payment not found'; end if;

  perform public.lock_student_money(v_student_id);

  select student_id into v_student_id
  from public.payments
  where id=p_payment_id and status='confirmed'
  for update;
  if v_student_id is null then raise exception 'Confirmed payment not found'; end if;

  v_remaining:=public.payment_unallocated_minor(p_payment_id);
  for v_oid in
    select o.id
    from public.obligations o
    where o.student_id=v_student_id
      and public.obligation_outstanding_minor(o.id)>0
    order by o.due_at,o.created_at,o.id
    for update
  loop
    exit when v_remaining<=0;
    v_alloc:=least(v_remaining,public.obligation_outstanding_minor(v_oid));
    if v_alloc>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor)
      values(p_payment_id,v_oid,v_alloc);
      v_remaining:=v_remaining-v_alloc;
      v_total:=v_total+v_alloc;
    end if;
  end loop;
  return v_total;
end
$function$;

-- ---------------------------------------------------------------------------
-- approve_payment_proof
-- ---------------------------------------------------------------------------
create or replace function public.approve_payment_proof(p_proof_id uuid, p_payment_method payment_method, p_payment_date date DEFAULT CURRENT_DATE, p_payment_reference text DEFAULT NULL::text, p_reviewer_note text DEFAULT NULL::text, p_approved_amount_minor bigint DEFAULT NULL::bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('approve_proofs');
  v_proof public.payment_proofs%rowtype;
  v_payment uuid;
  v_amount bigint;
  v_student_id uuid;
begin
  select student_id into v_student_id from public.payment_proofs where id=p_proof_id;
  if v_student_id is null then raise exception 'Payment proof not found'; end if;

  perform public.lock_student_money(v_student_id);

  select * into v_proof from public.payment_proofs where id=p_proof_id for update;
  if not found then raise exception 'Payment proof not found'; end if;
  if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
  v_amount:=coalesce(p_approved_amount_minor,v_proof.claimed_amount_minor);
  if v_amount is null or v_amount<=0 then raise exception 'Approved amount must be positive'; end if;
  perform 1 from public.students where id=v_proof.student_id for update;
  insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
  values(v_proof.student_id,'confirmed',v_amount,p_payment_method,p_payment_reference,
   coalesce(p_payment_date,current_date),
   concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
  returning id into v_payment;
  perform public.allocate_payment_oldest_first_internal(v_payment);
  update public.payment_proofs set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
    reviewed_at=now(),resulting_payment_id=v_payment,approved_amount_minor=v_amount where id=p_proof_id;
  perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
    jsonb_build_object('status','pending','claimed_amount_minor',v_proof.claimed_amount_minor),
    jsonb_build_object('status','approved','payment_id',v_payment,'claimed_amount_minor',v_proof.claimed_amount_minor,'approved_amount_minor',v_amount));
  perform private.reconcile_student_late_fees(v_proof.student_id);
  return v_payment;
end $function$;

-- ---------------------------------------------------------------------------
-- reverse_confirmed_payment
-- ---------------------------------------------------------------------------
create or replace function public.reverse_confirmed_payment(p_payment_id uuid, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('reverse_payments');
  v_payment public.payments%rowtype;
  v_reversal uuid;
  v_alloc record;
  v_student_id uuid;
begin
  if p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Reversal reason required';
  end if;

  select student_id into v_student_id from public.payments where id=p_payment_id;
  if v_student_id is null then
    raise exception 'Confirmed payment not found';
  end if;

  perform public.lock_student_money(v_student_id);

  select * into v_payment
  from public.payments
  where id=p_payment_id
  for update;

  if not found or v_payment.status<>'confirmed' then
    raise exception 'Confirmed payment not found';
  end if;
  if exists(select 1 from public.payments where reverses_payment_id=p_payment_id) then
    raise exception 'Payment already reversed';
  end if;

  perform 1 from public.students where id=v_payment.student_id for update;

  insert into public.payments(
    student_id,status,amount_minor,payment_method,payment_reference,
    payment_date,notes,reverses_payment_id,recorded_by
  )
  values(
    v_payment.student_id,'reversal',-v_payment.amount_minor,v_payment.payment_method,
    v_payment.payment_reference,current_date,'Reversal: '||trim(p_reason),v_payment.id,v_actor
  )
  returning id into v_reversal;

  for v_alloc in
    select a.id,a.obligation_id,
      a.amount_minor+coalesce((
        select sum(ra.amount_minor)
        from public.payment_allocations ra
        where ra.reverses_allocation_id=a.id
      ),0) as net_amount
    from public.payment_allocations a
    where a.payment_id=p_payment_id
    order by a.created_at,a.id
    for update
  loop
    if v_alloc.net_amount>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor,reverses_allocation_id)
      values(v_reversal,v_alloc.obligation_id,-v_alloc.net_amount,v_alloc.id);
    end if;
  end loop;

  perform public.write_audit(
    'payment_reversed','payment',p_payment_id::text,trim(p_reason),
    jsonb_build_object('amount_minor',v_payment.amount_minor),
    jsonb_build_object('reversal_payment_id',v_reversal,'reversed_amount_minor',v_payment.amount_minor)
  );
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  perform private.reconcile_student_late_fees(v_payment.student_id);
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  return v_reversal;
end
$function$;

-- ---------------------------------------------------------------------------
-- record_payment_refund
-- ---------------------------------------------------------------------------
create or replace function public.record_payment_refund(p_student_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('refund_student_credit');
  v_credit bigint;
  v_after bigint;
  v_remaining bigint;
  v_take bigint;
  v_name text;
  v_ids uuid[]:='{}'::uuid[];
  v_id uuid;
  v_pay record;
begin
  if p_amount_minor is null or p_amount_minor<=0 then
    raise exception 'Enter a refund amount greater than zero.';
  end if;
  if p_reason is null or length(trim(p_reason))=0 then
    raise exception 'A refund reason is required.';
  end if;

  perform public.lock_student_money(p_student_id);

  perform 1 from public.students where id=p_student_id for update;
  if not found then raise exception 'Student not found.'; end if;

  select p.full_name into v_name from public.profiles p where p.id=v_actor;

  v_credit:=public.student_credit_minor(p_student_id);

  if p_amount_minor>v_credit then
    raise exception 'Refund of EGP % is more than the EGP % this student has in available credit. Money already committed to an obligation cannot be refunded, and a refund cannot take a student below zero credit.',
      to_char(p_amount_minor::numeric/100,'FM999999990D00'),
      to_char(v_credit::numeric/100,'FM999999990D00');
  end if;

  v_remaining:=p_amount_minor;
  for v_pay in
    select pay.id, public.payment_unallocated_minor(pay.id) as available
    from public.payments pay
    where pay.student_id=p_student_id and pay.status='confirmed'
    order by pay.payment_date, pay.created_at, pay.id
    for update
  loop
    exit when v_remaining<=0;
    if v_pay.available<=0 then continue; end if;
    v_take:=least(v_remaining,v_pay.available);
    insert into public.payment_refunds(payment_id,student_id,amount_minor,reason,recorded_by,recorded_by_name)
    values(v_pay.id,p_student_id,v_take,trim(p_reason),v_actor,coalesce(v_name,'System'))
    returning id into v_id;
    v_ids:=v_ids||v_id;
    v_remaining:=v_remaining-v_take;
  end loop;

  if v_remaining>0 then
    raise exception 'The refund could not be applied to this student''s available credit. No refund was recorded.';
  end if;

  v_after:=public.student_credit_minor(p_student_id);

  perform public.write_audit(
    'student_refund_recorded','student',p_student_id::text,trim(p_reason),
    jsonb_build_object('available_credit_minor',v_credit),
    jsonb_build_object('amount_minor',p_amount_minor,'available_credit_after_minor',v_after,'refund_ids',to_jsonb(v_ids))
  );

  return jsonb_build_object(
    'student_id',p_student_id,
    'amount_minor',p_amount_minor,
    'available_credit_before_minor',v_credit,
    'available_credit_after_minor',v_after,
    'refund_ids',to_jsonb(v_ids)
  );
end $function$;

-- ---------------------------------------------------------------------------
-- waive_obligation_amount
-- ---------------------------------------------------------------------------
create or replace function public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('waive_late_fees');
 v_ob public.obligations%rowtype; v_outstanding bigint; v_allocated bigint;
 v_release bigint; v_take bigint; v_waiver uuid; v_alloc record;
 v_student_id uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_reason is null or length(trim(p_reason))=0 then raise exception 'Positive waiver and reason required'; end if;
 select student_id into v_student_id from public.obligations where id=p_obligation_id;
 if v_student_id is null then raise exception 'Only late-fee obligations can be waived'; end if;
 perform public.lock_student_money(v_student_id);
 select * into v_ob from public.obligations where id=p_obligation_id for update;
 if not found or v_ob.obligation_type<>'late_fee' then raise exception 'Only late-fee obligations can be waived'; end if;
 v_outstanding:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint into v_allocated from public.payment_allocations a join public.payments p on p.id=a.payment_id where a.obligation_id=p_obligation_id and p.status::text in ('confirmed','reversal');
 if p_amount_minor>v_outstanding+v_allocated then raise exception 'Waiver exceeds the remaining late-fee amount'; end if;
 v_release:=least(p_amount_minor,v_allocated);
 for v_alloc in
  select a.id,a.amount_minor from public.payment_allocations a join public.payments p on p.id=a.payment_id
  where a.obligation_id=p_obligation_id and p.status='confirmed'
  order by p.payment_date desc,p.created_at desc,a.id desc for update of a
 loop
  exit when v_release<=0;
  v_take:=least(v_release,v_alloc.amount_minor);
  if v_take=v_alloc.amount_minor then delete from public.payment_allocations where id=v_alloc.id;
  else update public.payment_allocations set amount_minor=amount_minor-v_take where id=v_alloc.id; end if;
  v_release:=v_release-v_take;
 end loop;
 if v_release>0 then raise exception 'Could not safely release the allocated portion of this late fee'; end if;
 insert into public.obligation_waivers(obligation_id,amount_minor,reason,created_by) values(p_obligation_id,p_amount_minor,trim(p_reason),v_actor) returning id into v_waiver;
 perform public.write_audit('late_fee_waived','obligation_waiver',v_waiver::text,trim(p_reason),
  jsonb_build_object('obligation_id',p_obligation_id,'outstanding_before_minor',v_outstanding,'allocated_released_minor',least(p_amount_minor,v_allocated)),
  jsonb_build_object('amount_minor',p_amount_minor,'outstanding_after_minor',public.obligation_outstanding_minor(p_obligation_id),'credit_restored_minor',least(p_amount_minor,v_allocated)));
 if least(p_amount_minor,v_allocated)>0 then
  perform public.allocate_student_credit_oldest_first_internal(v_ob.student_id);
 end if;
 return v_waiver;
end $function$;

-- ---------------------------------------------------------------------------
-- admin_update_student_obligation_due_date
-- ---------------------------------------------------------------------------
create or replace function public.admin_update_student_obligation_due_date(p_student_id uuid, p_obligation_id uuid, p_due_at date, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('edit_payment_schedule'); v_old date;
begin if p_due_at is null or coalesce(trim(p_reason),'')='' then raise exception 'New due date and reason are required'; end if;
perform public.lock_student_money(p_student_id);
select due_at into v_old from public.obligations where id=p_obligation_id and student_id=p_student_id and obligation_type='instalment' for update;
if not found then raise exception 'Student instalment not found'; end if;
update public.obligations set due_at=p_due_at where id=p_obligation_id;
perform public.write_audit('student_obligation_deadline_changed','obligation',p_obligation_id::text,trim(p_reason),jsonb_build_object('due_at',v_old),jsonb_build_object('due_at',p_due_at),null,jsonb_build_object('student_id',p_student_id));
perform private.reconcile_student_late_fees(p_student_id); perform public.allocate_student_credit_oldest_first_internal(p_student_id); end
$function$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230152000_money_constraints.sql
-- ---------------------------------------------------------------------------
-- 20261230152000_money_constraints.sql
--
-- Defect: the database accepted money rows that cannot be true.
--   * an allocation whose payment belongs to one student and whose obligation
--     belongs to another;
--   * an allocation larger than the obligation it is allocated to;
--   * allocations plus refunds that together exceed the payment they come from;
--   * a payment proof approved at zero or a negative amount;
--   * refunds totalling more than the payment being refunded;
--   * an approved amount recorded on a proof that is still pending or rejected.
--
-- Single-row rules go in as CHECK constraints. Rules that span rows go in as
-- BEFORE INSERT OR UPDATE trigger constraints, because Postgres cannot express a
-- cross-row sum as a CHECK; each one raises SQLSTATE 23514 like a check would.
--
-- Existing data: nothing is rewritten. The two CHECK constraints are validated
-- against the rows already present (payment_proofs is empty today). The trigger
-- constraints apply to new writes, and a final block checks the rows already
-- present so the migration fails loudly instead of leaving an inconsistency
-- behind. Every normal path - record payment, approve proof, reverse, refund,
-- waive, remove obligation, delete round - stays inside these limits by
-- construction and is re-proved in the test.

-- ---------------------------------------------------------------------------
-- 1. payment_proofs: the approved amount
-- ---------------------------------------------------------------------------
alter table public.payment_proofs drop constraint if exists proof_approved_amount_positive;
alter table public.payment_proofs
  add constraint proof_approved_amount_positive
  check (approved_amount_minor is null or approved_amount_minor > 0);

alter table public.payment_proofs drop constraint if exists proof_approved_amount_only_when_approved;
alter table public.payment_proofs
  add constraint proof_approved_amount_only_when_approved
  check (status = 'approved'::public.proof_status or approved_amount_minor is null);

-- ---------------------------------------------------------------------------
-- 2. payment_allocations: same student, within the obligation, within the payment
-- ---------------------------------------------------------------------------
create or replace function public.enforce_allocation_invariants()
returns trigger
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_payment_student uuid;
  v_payment_amount bigint;
  v_obligation_student uuid;
  v_obligation_amount bigint;
  v_alloc_for_obligation bigint;
  v_alloc_for_payment bigint;
  v_refunds_for_payment bigint;
  v_exclude uuid;
begin
  v_exclude:=case when tg_op='UPDATE' then old.id else null end;

  select p.student_id,p.amount_minor into v_payment_student,v_payment_amount
  from public.payments p where p.id=new.payment_id;
  if v_payment_student is null then
    raise exception 'Allocation refers to a payment that does not exist' using errcode='23503';
  end if;

  select o.student_id,o.amount_minor into v_obligation_student,v_obligation_amount
  from public.obligations o where o.id=new.obligation_id;
  if v_obligation_student is null then
    raise exception 'Allocation refers to an obligation that does not exist' using errcode='23503';
  end if;

  if v_payment_student<>v_obligation_student then
    raise exception 'Allocation rejected: the payment belongs to student % but the obligation belongs to student %',
      v_payment_student,v_obligation_student using errcode='23514';
  end if;

  select coalesce(sum(a.amount_minor),0)::bigint into v_alloc_for_obligation
  from public.payment_allocations a
  where a.obligation_id=new.obligation_id and a.id is distinct from v_exclude;
  if v_alloc_for_obligation+new.amount_minor>v_obligation_amount then
    raise exception 'Allocation rejected: allocations on this obligation would total EGP %, more than the EGP % the obligation asks for',
      to_char((v_alloc_for_obligation+new.amount_minor)::numeric/100,'FM999999990D00'),
      to_char(v_obligation_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  select coalesce(sum(a.amount_minor),0)::bigint into v_alloc_for_payment
  from public.payment_allocations a
  where a.payment_id=new.payment_id and a.id is distinct from v_exclude;
  select coalesce(sum(r.amount_minor),0)::bigint into v_refunds_for_payment
  from public.payment_refunds r
  where r.payment_id=new.payment_id;
  if v_alloc_for_payment+new.amount_minor+v_refunds_for_payment>v_payment_amount then
    raise exception 'Allocation rejected: allocations plus refunds on this payment would total EGP %, more than the EGP % paid',
      to_char((v_alloc_for_payment+new.amount_minor+v_refunds_for_payment)::numeric/100,'FM999999990D00'),
      to_char(v_payment_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  return new;
end
$function$;

drop trigger if exists payment_allocations_enforce_invariants on public.payment_allocations;
create trigger payment_allocations_enforce_invariants
  before insert or update on public.payment_allocations
  for each row execute function public.enforce_allocation_invariants();

-- ---------------------------------------------------------------------------
-- 3. payment_refunds: same student, within the payment
-- ---------------------------------------------------------------------------
create or replace function public.enforce_refund_invariants()
returns trigger
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_payment_student uuid;
  v_payment_amount bigint;
  v_refunds bigint;
  v_allocations bigint;
  v_exclude uuid;
begin
  v_exclude:=case when tg_op='UPDATE' then old.id else null end;

  select p.student_id,p.amount_minor into v_payment_student,v_payment_amount
  from public.payments p where p.id=new.payment_id;
  if v_payment_student is null then
    raise exception 'Refund refers to a payment that does not exist' using errcode='23503';
  end if;

  if v_payment_student<>new.student_id then
    raise exception 'Refund rejected: the payment belongs to student % but the refund is recorded against student %',
      v_payment_student,new.student_id using errcode='23514';
  end if;

  select coalesce(sum(r.amount_minor),0)::bigint into v_refunds
  from public.payment_refunds r
  where r.payment_id=new.payment_id and r.id is distinct from v_exclude;
  select coalesce(sum(a.amount_minor),0)::bigint into v_allocations
  from public.payment_allocations a
  where a.payment_id=new.payment_id;

  if v_refunds+new.amount_minor>v_payment_amount then
    raise exception 'Refund rejected: refunds on this payment would total EGP %, more than the EGP % paid',
      to_char((v_refunds+new.amount_minor)::numeric/100,'FM999999990D00'),
      to_char(v_payment_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  if v_refunds+new.amount_minor+v_allocations>v_payment_amount then
    raise exception 'Refund rejected: refunds plus allocations on this payment would total EGP %, more than the EGP % paid',
      to_char((v_refunds+new.amount_minor+v_allocations)::numeric/100,'FM999999990D00'),
      to_char(v_payment_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  return new;
end
$function$;

drop trigger if exists payment_refunds_enforce_invariants on public.payment_refunds;
create trigger payment_refunds_enforce_invariants
  before insert or update on public.payment_refunds
  for each row execute function public.enforce_refund_invariants();

-- ---------------------------------------------------------------------------
-- 4. Fail loudly if rows already in the database break a rule above
-- ---------------------------------------------------------------------------
do $check$
declare
  v_bad integer;
begin
  select count(*)::integer into v_bad from (
    select a.obligation_id from public.payment_allocations a
    group by a.obligation_id
    having sum(a.amount_minor)>(select o.amount_minor from public.obligations o where o.id=a.obligation_id)
  ) z;
  if v_bad>0 then
    raise exception 'Cannot add the allocation constraints: % obligation(s) already have more allocated than they ask for. Correct those rows first.',v_bad;
  end if;

  select count(*)::integer into v_bad from (
    select a.payment_id from public.payment_allocations a
    group by a.payment_id
    having sum(a.amount_minor)+coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.payment_id=a.payment_id),0)>(select p.amount_minor from public.payments p where p.id=a.payment_id)
  ) z;
  if v_bad>0 then
    raise exception 'Cannot add the payment constraints: % payment(s) already have allocations plus refunds above the amount paid. Correct those rows first.',v_bad;
  end if;

  select count(*)::integer into v_bad
  from public.payment_allocations a
  join public.payments p on p.id=a.payment_id
  join public.obligations o on o.id=a.obligation_id
  where p.student_id<>o.student_id;
  if v_bad>0 then
    raise exception 'Cannot add the allocation constraints: % allocation(s) already cross students. Correct those rows first.',v_bad;
  end if;

  select count(*)::integer into v_bad
  from public.payment_refunds r
  join public.payments p on p.id=r.payment_id
  where p.student_id<>r.student_id;
  if v_bad>0 then
    raise exception 'Cannot add the refund constraints: % refund(s) already cross students. Correct those rows first.',v_bad;
  end if;
end $check$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230152500_student_deletion_completes_the_login_and_can_resume.sql
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230153000_extra_charge_takes_the_money_lock_first.sql
-- ---------------------------------------------------------------------------
-- 20261230153000_extra_charge_takes_the_money_lock_first.sql
--
-- Defect: admin_add_student_extra_charge locked the student row with no advisory
-- lock at all, then inserted an obligation, whose insert trigger allocates the
-- student's credit and takes the per-student money advisory lock. That is the
-- opposite order to every payment path (advisory lock, then rows), so an extra
-- charge and a payment recorded at the same moment could deadlock.
--
-- This migration takes public.lock_student_money(p_student_id) before the
-- student row lock, so the extra-charge path acquires the same two resources in
-- the same order as everything else. Nothing else in the function changes.
--
-- Depends on public.lock_student_money from the lock-order migration
-- (20261230151500); the guard below refuses to run without it rather than
-- leaving a function that fails at call time.
--
-- Existing data: no row is rewritten and no result changes.

do $guard$
begin
  if not exists(
    select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='lock_student_money'
  ) then
    raise exception 'public.lock_student_money is missing: apply 20261230151500_money_advisory_lock_before_row_locks.sql first';
  end if;
  if position('perform public.lock_student_money(p_student_id);' in pg_get_functiondef('public.admin_add_student_extra_charge(uuid,text,bigint,date,text)'::regprocedure))>0 then
    raise exception 'admin_add_student_extra_charge already takes the money lock';
  end if;
end $guard$;

create or replace function public.admin_add_student_extra_charge(p_student_id uuid, p_description text, p_amount_minor bigint, p_due_at date, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('record_payments');
  v_obligation uuid;
begin
  if p_student_id is null
     or p_description is null or length(trim(p_description))=0
     or p_amount_minor is null or p_amount_minor<=0
     or p_due_at is null
     or p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Student, description, positive amount, due date and reason are required';
  end if;

  perform public.lock_student_money(p_student_id);
  perform 1 from public.students where id=p_student_id and is_active for update;
  if not found then raise exception 'Active student not found'; end if;

  insert into public.obligations(
    student_id,deposit_round_id,obligation_type,parent_obligation_id,
    description,amount_minor,due_at,created_by
  )
  values(
    p_student_id,null,'adjustment',null,trim(p_description),p_amount_minor,p_due_at,v_actor
  )
  returning id into v_obligation;

  perform public.write_audit(
    'student_extra_charge_created','obligation',v_obligation::text,
    null,null,
    jsonb_build_object(
      'student_id',p_student_id,'description',trim(p_description),
      'amount_minor',p_amount_minor,'due_at',p_due_at,'reason',trim(p_reason)
    )
  );

  return v_obligation;
end
$function$;

revoke all on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) from public, anon;
grant execute on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) to authenticated;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230153500_revoke_anonymous_execute_and_tighten_search_path.sql
-- ---------------------------------------------------------------------------
-- 20261230153500_revoke_anonymous_execute_and_tighten_search_path.sql
--
-- Defect: five SECURITY DEFINER functions were executable by anyone, because
-- they were created without a revoke and therefore carried the default EXECUTE
-- to PUBLIC. Two of them are money and account functions:
--   public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)
--   public.admin_set_committee_active(uuid,boolean,text)
-- plus public.admin_student_directory(), public.student_directory_rows() and the
-- trigger function private.remove_round_audience_member_on_obligation_delete().
-- Each has its own permission check inside, so an anonymous caller got a
-- refusal rather than data, but an anonymous caller should never reach a
-- SECURITY DEFINER money function at all. student_directory_rows() also ran with
-- search_path=public, so an unqualified name inside it would resolve through the
-- caller's schema instead of being pinned.
--
-- This migration:
--   1. revokes PUBLIC and anon EXECUTE from all five, granting authenticated
--      only where a signed-in caller legitimately needs it;
--   2. pins student_directory_rows() to search_path='' (its body is already
--      fully schema-qualified);
--   3. removes the leftover anon table privileges (TRUNCATE, REFERENCES,
--      TRIGGER, MAINTAIN) that Supabase's default grants left on three tables.
--      Row level security does not apply to TRUNCATE, so the grant was a real
--      hole even though nothing legitimate used it.
--
-- Existing data: no row is rewritten. Signed-in committee and student callers
-- keep exactly the access they had.

revoke all on function public.approve_payment_proof(uuid,public.payment_method,date,text,text,bigint) from public, anon;
grant execute on function public.approve_payment_proof(uuid,public.payment_method,date,text,text,bigint) to authenticated;

revoke all on function public.admin_set_committee_active(uuid,boolean,text) from public, anon;
grant execute on function public.admin_set_committee_active(uuid,boolean,text) to authenticated;

revoke all on function public.admin_student_directory() from public, anon;
grant execute on function public.admin_student_directory() to authenticated;

revoke all on function public.student_directory_rows() from public, anon;
grant execute on function public.student_directory_rows() to authenticated;

revoke all on function private.remove_round_audience_member_on_obligation_delete() from public, anon, authenticated;

alter function public.student_directory_rows() set search_path = '';

revoke truncate, references, trigger on table
  public.obligation_waiver_reinstatements,
  public.deposit_round_audience_members,
  public.student_financial_directory
from anon;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230154000_indexes_for_the_queries_that_scan.sql
-- ---------------------------------------------------------------------------
-- 20261230154000_indexes_for_the_queries_that_scan.sql
--
-- Three foreign keys have no supporting index, so the queries that filter on
-- them read the whole table, and every delete of the referenced row has to scan
-- the child table to enforce the constraint. Each index below names the queries
-- it serves; they are the ones I found by reading every function body in the
-- database and matching it against pg_index.
--
-- Existing data: no row is rewritten. The indexes are built on tables that hold
-- a few hundred rows today.

-- 1. obligations(deposit_round_id)
--    admin_delete_deposit_round      where deposit_round_id = p_round_id
--    admin_get_deposit_round_audience where deposit_round_id = p_round_id
--    admin_update_deposit_round_audience where deposit_round_id = p_round_id
--    and the ON DELETE RESTRICT check when a deposit round is removed.
create index if not exists obligations_round_idx
  on public.obligations (deposit_round_id);

-- 2. impersonation_sessions(student_id)
--    start_student_impersonation / end_student_impersonation and
--    admin_get_impersonated_student_portal_data filter on student_id, and the
--    ON DELETE RESTRICT check when a student row is deleted scans this table.
create index if not exists impersonation_sessions_student_idx
  on public.impersonation_sessions (student_id);

-- 3. audit_logs(impersonated_student_id)
--    audit_logs only grows, and deleting a student row makes Postgres scan all
--    of it to apply ON DELETE SET NULL on this column. The dossier and the audit
--    page also read impersonation history by student.
create index if not exists audit_logs_impersonated_student_idx
  on public.audit_logs (impersonated_student_id);

-- Not added, with the reason: obligations(parent_obligation_id) is covered for
-- the only rows that use it (late fees) by the partial unique index
-- one_late_fee_per_parent, and obligations, impersonation_sessions and
-- students are small enough today that a wider index set would cost more in
-- write time than it saves in reads.

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230154500_revoke_sessions_for_committee_accounts.sql
-- ---------------------------------------------------------------------------
-- 20261230154500_revoke_sessions_for_committee_accounts.sql
--
-- Defect: session revoke only worked for students. admin_revoke_user_sessions
-- required super admin and refused any target that was not a student, and
-- admin_reset_committee_password set a new password but left every existing
-- session of that committee account alive, so resetting a committee password
-- did not end the sessions it was meant to end.
--
-- What this migration does:
--   1. admin_revoke_user_sessions accepts a committee or super admin target when
--      the caller holds manage_committee_accounts. Student targets keep the old
--      rule exactly: super admin only. It also refuses a caller revoking their
--      own sessions, and it keeps the existing audit action key for students
--      while writing committee_sessions_revoked for the new case.
--   2. admin_reset_committee_password revokes the target's sessions as part of
--      the reset and records the reset in the audit log, which it did not do
--      before. The password is still returned to the caller once, as now.
--
-- Existing data: no row is rewritten. Sessions already revoked stay revoked;
-- nothing is re-run.

do $guard$
declare
  v_checks text[][]:=array[
    ['public.admin_revoke_user_sessions(uuid)','if not exists(select 1 from public.profiles where id=p_user_id and role=''student'') then raise exception ''Student account not found''; end if;'],
    ['public.admin_reset_committee_password(uuid)','return jsonb_build_object(''success'',true,''email'',v_profile.email,''full_name'',v_profile.full_name,''password'',v_pw);']
  ];
  i integer;
begin
  for i in 1..array_length(v_checks,1) loop
    if position(v_checks[i][2] in pg_get_functiondef(v_checks[i][1]::regprocedure))=0 then
      raise exception 'Migration written against a live body that has changed since: %', v_checks[i][1];
    end if;
  end loop;
end $guard$;

create or replace function public.admin_revoke_user_sessions(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=(select auth.uid());
  v_role public.app_role;
  v_count integer;
  v_action text;
  v_reason text;
begin
  if v_actor is null then
    raise exception 'Authentication required' using errcode='28000';
  end if;
  if v_actor=p_user_id then
    raise exception 'You cannot revoke your own sessions';
  end if;

  select p.role into v_role from public.profiles p where p.id=p_user_id and p.is_active;
  if v_role is null then
    raise exception 'Account not found';
  end if;

  if v_role='student'::public.app_role then
    -- Students: unchanged, super admin only.
    perform public.require_super_admin();
    v_action:='student_sessions_revoked';
    v_reason:='Temporary password reset';
  else
    -- Committee and super admin accounts: whoever manages committee accounts.
    perform public.require_permission('manage_committee_accounts');
    v_action:='committee_sessions_revoked';
    v_reason:='Committee session revoked';
  end if;

  delete from auth.sessions where user_id=p_user_id;
  get diagnostics v_count=row_count;

  perform public.write_audit(
    v_action,'profile',p_user_id::text,v_reason,null,
    jsonb_build_object('sessions_revoked',v_count,'target_role',v_role)
  );
  return v_count;
end $function$;

revoke all on function public.admin_revoke_user_sessions(uuid) from public, anon;
grant execute on function public.admin_revoke_user_sessions(uuid) to authenticated;

create or replace function public.admin_reset_committee_password(p_profile_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid := public.require_permission('manage_committee_accounts'); v_profile public.profiles%rowtype; v_pw text; v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%'; i int; v_revoked integer;
begin
 select * into v_profile from public.profiles where id = p_profile_id for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role = 'student'::public.app_role then raise exception 'Use the student reset flow for student accounts.'; end if;
 v_pw := '';
 for i in 1..24 loop
  v_pw := v_pw || substr(v_alpha, 1 + (get_byte(extensions.gen_random_bytes(1),0) % length(v_alpha)), 1);
 end loop;
 update auth.users set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')), updated_at = now() where id = p_profile_id;
 if not found then raise exception 'This account has no sign-in record.'; end if;

 -- A reset that leaves the old sessions alive has not locked anyone out.
 delete from auth.sessions where user_id = p_profile_id;
 get diagnostics v_revoked = row_count;

 perform public.write_audit(
   'committee_password_reset','profile',p_profile_id::text,'Password reset by committee manager',
   null, jsonb_build_object('sessions_revoked',v_revoked,'target_role',v_profile.role)
 );

 return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'password',v_pw,'sessions_revoked',v_revoked);
end $function$;

revoke all on function public.admin_reset_committee_password(uuid) from public, anon;
grant execute on function public.admin_reset_committee_password(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230155500_password_reset_cannot_be_self_approved_and_can_be_reissued.sql
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230170000_late_fee_falls_due_the_day_after_its_deadline.sql
-- ---------------------------------------------------------------------------
-- 20261230170000_late_fee_falls_due_the_day_after_its_deadline.sql
--
-- Defect: a late fee's due date was copied from its parent obligation's due date
-- at the moment the fee was created, and nothing moved it afterwards. When the
-- parent's deadline later moved - a round edit, a global deadline extension, or a
-- manual due-date change - the fee kept the date it was born with. The database
-- today holds three fees all due 2026-10-01: one belongs to a deposit due
-- 2026-12-29 and two to deposits due 2027-01-15.
--
-- This is not only a display problem. Payments and student credit are allocated
-- oldest-first by due date (public.allocate_payment_oldest_first_internal and
-- public.allocate_student_credit_oldest_first_internal), so a fee dated in the
-- past takes a student's money ahead of the deposit the fee belongs to.
--
-- The rule: a late fee falls due the day after the deadline it relates to. That
-- is a statement about the relationship, not about the moment of creation, so it
-- holds on insert and on every later move of the parent's deadline, and it holds
-- whether or not the fee already carries money. A fee dated to a deadline that no
-- longer exists is wrong in both directions.
--
-- What this migration does:
--   1. BEFORE INSERT on public.obligations: a late fee's due date is the parent's
--      due date plus one day, from whatever path creates it. It lives in a
--      trigger rather than inside the reconciliation function so a second
--      creation path added later cannot quietly break the rule. It is named to
--      fire before obligations_auto_allocate_student_credit, so credit allocation
--      sees the corrected date on the same insert.
--   2. AFTER UPDATE OF due_at on public.obligations: when a parent's deadline
--      moves, its late-fee children move with it, to one day after. Again a
--      trigger rather than patching each function that can move a date.
--   3. A backfill of existing fee rows, but only where the parent still exists and
--      the fee has no money allocated to it. A fee that already holds an
--      allocation is left where it is: moving its date would move money, and that
--      is a separate decision from repairing a stale date.
--   4. Each change is written to the audit log with the old and new date.
--
-- Existing data: the backfill changes due_at only. No row is inserted or deleted,
-- and no allocation is touched.
--
-- Live count at the time of writing: 3 late fees, 3 with a live parent, 0 with an
-- allocation, 3 to correct, 0 already correct.

do $guard$
begin
  if not exists(
    select 1 from information_schema.columns
    where table_schema='public' and table_name='obligations' and column_name='parent_obligation_id'
  ) then
    raise exception 'public.obligations.parent_obligation_id is missing: this migration is written for the current schema';
  end if;
  if exists(
    select 1 from pg_trigger
    where tgrelid='public.obligations'::regclass and tgname='obligations_before_late_fee_due_date'
  ) then
    raise exception 'obligations_before_late_fee_due_date already exists: this migration has been applied';
  end if;
end $guard$;

create or replace function private.set_late_fee_due_date()
 returns trigger
 language plpgsql
 security definer
 set search_path TO ''
as $function$
declare
  v_parent_due date;
begin
  if new.obligation_type='late_fee' and new.parent_obligation_id is not null then
    select o.due_at into v_parent_due
    from public.obligations o
    where o.id=new.parent_obligation_id;

    if v_parent_due is not null then
      new.due_at := v_parent_due + 1;
    end if;
  end if;

  return new;
end
$function$;

create or replace function private.carry_late_fee_due_dates()
 returns trigger
 language plpgsql
 security definer
 set search_path TO ''
as $function$
declare
  r record;
begin
  if new.due_at is distinct from old.due_at and new.due_at is not null and pg_trigger_depth() < 4 then
    for r in
      select c.id, c.due_at as old_due, new.due_at + 1 as new_due
      from public.obligations c
      where c.parent_obligation_id=new.id
        and c.obligation_type='late_fee'
        and c.due_at is distinct from new.due_at + 1
      order by c.id
    loop
      update public.obligations set due_at=r.new_due where id=r.id;

      perform public.write_audit(
        'late_fee_due_date_followed_deadline','obligation',r.id::text,
        'Parent deadline moved, so the late fee moved with it to the day after',
        jsonb_build_object('due_at',r.old_due,'parent_due_at',old.due_at),
        jsonb_build_object('due_at',r.new_due,'parent_due_at',new.due_at)
      );
    end loop;
  end if;

  return null;
end
$function$;

revoke all on function private.set_late_fee_due_date() from public, anon, authenticated;
revoke all on function private.carry_late_fee_due_dates() from public, anon, authenticated;

drop trigger if exists obligations_before_late_fee_due_date on public.obligations;
create trigger obligations_before_late_fee_due_date
  before insert on public.obligations
  for each row execute function private.set_late_fee_due_date();

drop trigger if exists obligations_after_due_date_carries_late_fees on public.obligations;
create trigger obligations_after_due_date_carries_late_fees
  after update of due_at on public.obligations
  for each row execute function private.carry_late_fee_due_dates();

do $backfill$
declare
  r record;
  v_fixed integer := 0;
begin
  for r in
    select f.id, f.due_at as old_due, par.due_at + 1 as new_due
    from public.obligations f
    join public.obligations par on par.id=f.parent_obligation_id
    where f.obligation_type='late_fee'
      and par.due_at is not null
      and f.due_at is distinct from par.due_at + 1
      and not exists (
        select 1 from public.payment_allocations a where a.obligation_id=f.id
      )
    order by f.created_at, f.id
  loop
    update public.obligations set due_at=r.new_due where id=r.id;

    perform public.write_audit(
      'late_fee_due_date_corrected','obligation',r.id::text,
      'Late fee due date set to the day after the deadline it relates to',
      jsonb_build_object('due_at',r.old_due),
      jsonb_build_object('due_at',r.new_due)
    );

    v_fixed := v_fixed + 1;
  end loop;

  raise notice 'late fee due dates corrected: %', v_fixed;
end $backfill$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230180000_committee_password_reset_requires_change.sql
-- ---------------------------------------------------------------------------
-- 20261230180000_committee_password_reset_requires_change.sql
--
-- Defect: public.admin_reset_committee_password issued a new temporary password
-- and revoked the account's sessions, but never set profiles.must_change_password.
-- Student creation and the student reset flow both set that flag, so a student
-- with a temporary password is made to choose a new one at first sign-in. A
-- committee member was not: the temporary password kept working indefinitely,
-- which is the whole point of calling it temporary.
--
-- This restates the function with the flag set in the same transaction as the
-- password change, records the flag in the audit row, and returns it so the
-- account management screen can say so. Nothing else about the function changes:
-- the same permission check, the same 24-character password from the same
-- alphabet, the same session revoke, the same audit key, the same return fields
-- plus one.
--
-- Existing data: no row is rewritten by this migration. Accounts reset before it
-- keep whatever flag they had; the next reset sets it.

do $guard$
begin
  if not exists(
    select 1 from information_schema.columns
    where table_schema='public' and table_name='profiles' and column_name='must_change_password'
  ) then
    raise exception 'public.profiles.must_change_password is missing: this migration is written for the current schema';
  end if;
  if position('must_change_password' in (
    select p.prosrc from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='admin_reset_committee_password'
  ))>0 then
    raise exception 'admin_reset_committee_password already sets must_change_password';
  end if;
end $guard$;

create or replace function public.admin_reset_committee_password(p_profile_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_actor uuid := public.require_permission('manage_committee_accounts'); v_profile public.profiles%rowtype; v_pw text; v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%'; i int; v_revoked integer;
begin
 select * into v_profile from public.profiles where id = p_profile_id for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role = 'student'::public.app_role then raise exception 'Use the student reset flow for student accounts.'; end if;
 v_pw := '';
 for i in 1..24 loop
  v_pw := v_pw || substr(v_alpha, 1 + (get_byte(extensions.gen_random_bytes(1),0) % length(v_alpha)), 1);
 end loop;
 update auth.users set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')), updated_at = now() where id = p_profile_id;
 if not found then raise exception 'This account has no sign-in record.'; end if;

 -- A temporary password nobody is forced to change is not temporary.
 update public.profiles set must_change_password = true, updated_at = now() where id = p_profile_id;

 -- A reset that leaves the old sessions alive has not locked anyone out.
 delete from auth.sessions where user_id = p_profile_id;
 get diagnostics v_revoked = row_count;

 perform public.write_audit(
   'committee_password_reset','profile',p_profile_id::text,'Password reset by committee manager',
   null, jsonb_build_object('sessions_revoked',v_revoked,'target_role',v_profile.role,'must_change_password',true)
 );

 return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'password',v_pw,'sessions_revoked',v_revoked,'must_change_password',true);
end
$function$;

revoke all on function public.admin_reset_committee_password(uuid) from public, anon;
grant execute on function public.admin_reset_committee_password(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230190000_waive_late_fee_skips_reversed_allocations.sql
-- ---------------------------------------------------------------------------
-- 20261230190000_waive_late_fee_skips_reversed_allocations.sql
--
-- Defect: waive_obligation_amount releases allocated money from a late fee by
-- deleting or part-reducing allocation rows. It walks rows from confirmed
-- payments, but a reversed payment leaves two rows on the obligation: the base
-- allocation and its reversal child, which references the base row with
-- ON DELETE RESTRICT (payment_allocations_reverses_allocation_id_fkey).
-- When a waiver's release reaches a base row that has a reversal child, the
-- delete aborts the whole waiver with a foreign-key error. When the take is
-- partial, the base row is reduced while the reversal child keeps its old
-- amount, so the pair no longer nets to zero and that student's wallet stops
-- reconciling. The extra-charge edit then fails later with "The student wallet
-- did not reconcile. No changes were saved."
--
-- The reversed pair already contributes zero to the obligation, so it is not
-- money to release. This migration excludes base rows that have a reversal
-- child from the release loop and changes nothing else: the outstanding
-- amount, the allocation total, the waiver row and the credit reallocation are
-- untouched.
--
-- Callers of waive_obligation_amount: the frontend only (RPC with obligation
-- id, amount and reason). No database function calls it, and its signature and
-- grants are unchanged, so the frontend call resolves exactly as before.
--
-- Existing data: nothing is rewritten. The only change is which allocation rows
-- a future waiver may release.

do $guard$
declare
  v_def text;
  v_anchor constant text := '  where a.obligation_id=p_obligation_id and p.status=''confirmed''';
begin
  v_def := pg_get_functiondef('public.waive_obligation_amount(uuid,bigint,text)'::regprocedure);
  if position('reverses_allocation_id=a.id' in v_def) > 0 then
    raise exception 'waive_obligation_amount already skips reversed allocations: this migration has been applied';
  end if;
  if position(v_anchor in v_def) = 0 then
    raise exception 'Anchor not found in the live waive_obligation_amount body: it changed since this migration was written, stopping';
  end if;

  v_def := replace(
    v_def,
    v_anchor,
    v_anchor || E'\n    and not exists (select 1 from public.payment_allocations r where r.reverses_allocation_id=a.id)'
  );

  execute v_def;
end $guard$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230190500_approval_above_claim_needs_a_reason.sql
-- ---------------------------------------------------------------------------
-- 20261230190500_approval_above_claim_needs_a_reason.sql
--
-- Defect: approve_payment_proof records a payment for whatever amount the
-- reviewer approves. The only checks are that it is positive and that it is
-- only set on approval. Nothing compares it with the amount the student
-- claimed, so a mistyped approval (150000 for 1500) becomes a real payment a
-- hundred times too large, shows as a large credit, and passes the wallet
-- identity check, because that check compares allocations with payment totals,
-- not with what was owed.
--
-- This migration refuses an approval above the claimed amount unless the
-- reviewer writes a reason in the reviewer note, which the review dialog
-- already collects (field #review-note, sent as p_reviewer_note) and which is
-- already copied onto the payment's notes. No new argument, no signature
-- change, no frontend change.
--
-- Callers of approve_payment_proof: the frontend only (RPC). No database
-- function calls it. Signature, defaults and grants are unchanged.
--
-- Existing data: nothing is rewritten. Only a future approval is refused.

do $guard$
declare
  v_def text;
  v_anchor constant text := '  if v_amount is null or v_amount<=0 then raise exception ''Approved amount must be positive''; end if;';
begin
  v_def := pg_get_functiondef('public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)'::regprocedure);
  if position('is more than the' in v_def) > 0 then
    raise exception 'approve_payment_proof already refuses an approval above the claim: this migration has been applied';
  end if;
  if position(v_anchor in v_def) = 0 then
    raise exception 'Anchor not found in the live approve_payment_proof body: it changed since this migration was written, stopping';
  end if;

  v_def := replace(
    v_def,
    v_anchor,
    v_anchor || E'\n' ||
    '  if v_proof.claimed_amount_minor is not null' || E'\n' ||
    '     and v_amount > v_proof.claimed_amount_minor' || E'\n' ||
    '     and coalesce(btrim(p_reviewer_note),'''')='''' then' || E'\n' ||
    '    raise exception ''Approved amount % is more than the % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', v_amount, v_proof.claimed_amount_minor;' || E'\n' ||
    '  end if;'
  );

  execute v_def;
end $guard$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230191000_payment_proof_must_exist_in_storage.sql
-- ---------------------------------------------------------------------------
-- 20261230191000_payment_proof_must_exist_in_storage.sql
--
-- Defect: submit_payment_proof and admin_submit_payment_proof check that the
-- storage path sits in the student's own folder and nothing else. A proof row
-- can therefore exist with no object behind it, and the committee can approve
-- a payment whose evidence link leads nowhere.
--
-- This migration adds one helper that asks storage whether the object exists,
-- and calls it from both submit paths before the proof row is written. The
-- bucket is payment-proofs, which is where the student page uploads.
--
-- Callers: the frontend only, both RPCs. No database function calls either.
-- Signatures and grants are unchanged.
--
-- Existing data: nothing is rewritten. A future submission with no uploaded
-- file is refused with a message that says to upload first.

create or replace function private.payment_proof_object_exists(p_path text)
 returns boolean
 language sql
 stable
 security definer
 set search_path TO ''
as $function$
  select exists(
    select 1 from storage.objects o
    where o.bucket_id='payment-proofs' and o.name=p_path
  );
$function$;

revoke all on function private.payment_proof_object_exists(text) from public, anon, authenticated;

do $guard$
declare
  v_def text;
  v_anchor_student constant text := ' if split_part(p_storage_path,''/'',1)<>v_student::text then raise exception ''Proof must be in student folder'' using errcode=''42501''; end if;';
  v_anchor_admin constant text := '    raise exception ''Proof file must be stored in the impersonated student folder'';' || E'\n' || '  end if;';
  v_check constant text := E'\n if not private.payment_proof_object_exists(trim(p_storage_path)) then raise exception ''The proof file is not in storage yet. Upload the file, then submit.''; end if;';
  v_check_admin constant text := E'\n  if not private.payment_proof_object_exists(trim(p_storage_path)) then raise exception ''The proof file is not in storage yet. Upload the file, then submit.''; end if;';
begin
  v_def := pg_get_functiondef('public.submit_payment_proof(bigint,text,text)'::regprocedure);
  if position('payment_proof_object_exists' in v_def) > 0 then
    raise exception 'submit_payment_proof already checks storage: this migration has been applied';
  end if;
  if position(v_anchor_student in v_def) = 0 then
    raise exception 'Anchor not found in the live submit_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_anchor_student, v_anchor_student || v_check);

  v_def := pg_get_functiondef('public.admin_submit_payment_proof(bigint,text,text)'::regprocedure);
  if position(v_anchor_admin in v_def) = 0 then
    raise exception 'Anchor not found in the live admin_submit_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_anchor_admin, v_anchor_admin || v_check_admin);
end $guard$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230191500_revoke_table_level_truncate_from_clients.sql
-- ---------------------------------------------------------------------------
-- 20261230191500_revoke_table_level_truncate_from_clients.sql
--
-- Defect: every table in public carries TRUNCATE, REFERENCES and TRIGGER for
-- the anon and authenticated roles. PostgREST cannot issue any of those, so
-- nothing is reachable through the API today, but a signed-in student holds
-- TRUNCATE on payments, obligations, students and the rest. One invoker-rights
-- function that ever runs attacker-supplied SQL turns that into an empty
-- ledger.
--
-- This migration removes those three table-level privileges from anon,
-- authenticated and PUBLIC on every table in public. SELECT, INSERT, UPDATE and
-- DELETE grants are untouched, as are the owners' and service_role's.
--
-- Callers: none. No function or policy depends on these grants; RLS and the
-- SECURITY DEFINER functions are unaffected.
--
-- Existing data: nothing is rewritten.

do $do$
declare
  r record;
begin
  for r in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and c.relkind in ('r','p','v','m')
    order by c.relname
  loop
    execute format('revoke truncate, references, trigger on public.%I from public, anon, authenticated', r.relname);
  end loop;
end $do$;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230192000_drop_duplicate_late_fee_unique_index.sql
-- ---------------------------------------------------------------------------
-- 20261230192000_drop_duplicate_late_fee_unique_index.sql
--
-- Defect: two identical partial unique indexes exist on the same column with
-- the same predicate: one_late_fee_per_parent and
-- obligations_one_late_fee_per_parent, both on obligations(parent_obligation_id)
-- where obligation_type='late_fee'. Every late fee insert pays for both, and
-- 20261230154000 reasons about only the first, so dropping the wrong one later
-- would silently remove the rule.
--
-- This migration drops obligations_one_late_fee_per_parent and keeps
-- one_late_fee_per_parent, the one the rest of the schema's comments name.
-- Neither is a constraint-backed index, so nothing depends on the name.
--
-- Callers: none. The surviving index enforces the same rule.
--
-- Existing data: nothing is rewritten. The duplicate is rebuilt from the
-- surviving index.

do $guard$
begin
  if not exists (select 1 from pg_indexes where schemaname='public' and indexname='one_late_fee_per_parent') then
    raise exception 'one_late_fee_per_parent is missing: stopping rather than leaving no unique index on late fees';
  end if;
end $guard$;

drop index if exists public.obligations_one_late_fee_per_parent;

-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230192500_settings_readable_by_students_only_where_needed.sql
-- ---------------------------------------------------------------------------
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
-- ---------------------------------------------------------------------------
-- from supabase/migrations/20261230193000_approval_refusal_in_egp.sql
-- ---------------------------------------------------------------------------
-- 20261230193000_approval_refusal_in_egp.sql
--
-- Defect: the refusal added by 20261230190500 prints raw minor units, so a
-- committee member reads "120000 is more than the 100000". The portal shows
-- money in EGP everywhere else, and the person reading this message is the one
-- deciding whether the amount is right.
--
-- This migration changes the wording only: both amounts are formatted as EGP
-- with two decimals and thousands separators, so the message reads
-- "Approved amount EGP 1,200.00 is more than the EGP 1,000.00 the student
-- claimed. Write the reason in the reviewer note to approve it. No changes
-- were saved."
--
-- Callers of approve_payment_proof: the frontend only, no database caller.
-- Signature, defaults and grants are unchanged.
--
-- Existing data: nothing is rewritten. Only the text of a refusal changes.

do $guard$
declare
  v_def text;
  v_old constant text := 'raise exception ''Approved amount % is more than the % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', v_amount, v_proof.claimed_amount_minor;';
  v_new constant text := 'raise exception ''Approved amount EGP % is more than the EGP % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', to_char(v_amount/100.0,''FM999,999,990.00''), to_char(v_proof.claimed_amount_minor/100.0,''FM999,999,990.00'');';
begin
  v_def := pg_get_functiondef('public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)'::regprocedure);
  if position('Approved amount EGP %' in v_def) > 0 then
    raise exception 'approve_payment_proof already refuses in EGP: this migration has been applied';
  end if;
  if position(v_old in v_def) = 0 then
    raise exception 'Anchor not found in the live approve_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_old, v_new);
end $guard$;
