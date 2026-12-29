-- Recorded in production as version 20261229195442, name "payment_refunds".
--
-- This migration was applied to production before it was committed, so the repo
-- could not rebuild the refund schema. Everything below is taken verbatim from
-- production: the table definition with its constraints, both indexes, the
-- row-level security setting, the table grant, both SELECT policies, and the
-- column defaults.
--
-- Do not re-apply this to production; it is already recorded there. It is here
-- so a database rebuilt from supabase/migrations ends up with the same schema.
--
-- One part is deliberately not reproduced: the original body of
-- public.record_payment_refund(p_payment_id, p_amount_minor, p_reason). It was
-- replaced in 20261229205605_student_credit_refund, which is the tracked
-- definition, and that migration drops the old signature with
-- DROP FUNCTION IF EXISTS before creating the student-scoped replacement, so a
-- rebuild does not need the original body. The original text could not be
-- recovered verbatim and is not reconstructed here.

create table public.payment_refunds (
  id uuid default gen_random_uuid() not null,
  payment_id uuid not null,
  student_id uuid not null,
  amount_minor bigint not null,
  reason text not null,
  recorded_by uuid,
  recorded_by_name text not null,
  created_at timestamp with time zone default now() not null,
  constraint payment_refunds_pkey primary key (id),
  constraint payment_refunds_amount_minor_check check (amount_minor > 0),
  constraint payment_refunds_reason_check check (length(trim(both from reason)) > 0),
  constraint payment_refunds_payment_id_fkey foreign key (payment_id) references public.payments(id) on delete restrict,
  constraint payment_refunds_student_id_fkey foreign key (student_id) references public.students(id) on delete restrict,
  constraint payment_refunds_recorded_by_fkey foreign key (recorded_by) references public.profiles(id) on delete set null
);

create index payment_refunds_payment_idx on public.payment_refunds using btree (payment_id);
create index payment_refunds_student_created_idx on public.payment_refunds using btree (student_id, created_at desc);

alter table public.payment_refunds enable row level security;

grant select on public.payment_refunds to authenticated;

create policy payment_refunds_committee_read on public.payment_refunds
  as permissive for select to authenticated
  using (public.has_permission('view_financial_records'::text));

create policy payment_refunds_student_read on public.payment_refunds
  as permissive for select to authenticated
  using (exists (
    select 1
    from public.students s
    where s.id = payment_refunds.student_id
      and s.profile_id = auth.uid()
  ));
