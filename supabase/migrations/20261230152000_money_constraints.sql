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
