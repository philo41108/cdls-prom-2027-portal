-- A reversal must be allowed when the original payment left money as credit.
--
-- The allocation guard compared the sum of a payment's allocations against the
-- payment amount without regard to sign. A reversal is a negative payment, so a
-- reversal of -1,000 against a -1,500 payment read as "-1,000 is more than
-- -1,500" and was refused. Any payment that left part of itself unallocated as
-- credit therefore could not be reversed at all. Compare magnitudes instead.

begin;

drop function if exists public.payment_allocations_enforce_invariants();

create or replace function public.enforce_allocation_invariants()
returns trigger
language plpgsql
security definer
set search_path to ''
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
  v_exclude := case when tg_op='UPDATE' then old.id else null end;

  select p.student_id, p.amount_minor into v_payment_student, v_payment_amount
  from public.payments p where p.id = new.payment_id;
  if v_payment_student is null then
    raise exception 'Allocation refers to a payment that does not exist' using errcode='23503';
  end if;

  select o.student_id, o.amount_minor into v_obligation_student, v_obligation_amount
  from public.obligations o where o.id = new.obligation_id;
  if v_obligation_student is null then
    raise exception 'Allocation refers to an obligation that does not exist' using errcode='23503';
  end if;

  if v_payment_student <> v_obligation_student then
    raise exception 'Allocation rejected: the payment belongs to student % but the obligation belongs to student %',
      v_payment_student, v_obligation_student using errcode='23514';
  end if;

  select coalesce(sum(a.amount_minor),0)::bigint into v_alloc_for_obligation
  from public.payment_allocations a
  where a.obligation_id = new.obligation_id and a.id is distinct from v_exclude;
  if abs(v_alloc_for_obligation + new.amount_minor) > abs(v_obligation_amount) then
    raise exception 'Allocation rejected: allocations on this obligation would total EGP %, more than the EGP % the obligation asks for',
      to_char((v_alloc_for_obligation + new.amount_minor)::numeric/100,'FM999999990D00'),
      to_char(v_obligation_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  select coalesce(sum(a.amount_minor),0)::bigint into v_alloc_for_payment
  from public.payment_allocations a
  where a.payment_id = new.payment_id and a.id is distinct from v_exclude;
  select coalesce(sum(r.amount_minor),0)::bigint into v_refunds_for_payment
  from public.payment_refunds r
  where r.payment_id = new.payment_id;
  if abs(v_alloc_for_payment + new.amount_minor + v_refunds_for_payment) > abs(v_payment_amount) then
    raise exception 'Allocation rejected: allocations plus refunds on this payment would total EGP %, more than the EGP % paid',
      to_char((v_alloc_for_payment + new.amount_minor + v_refunds_for_payment)::numeric/100,'FM999999990D00'),
      to_char(v_payment_amount::numeric/100,'FM999999990D00') using errcode='23514';
  end if;

  return new;
end
$function$;

commit;
