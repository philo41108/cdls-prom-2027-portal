-- Automatically apply existing student credit whenever a new obligation is created.
-- Allocation order matches the portal's established oldest-first rule: due date,
-- then creation timestamp, then obligation id. Credit is consumed from the oldest
-- confirmed payment first. Allocation records are real payment_allocations rows.
--
-- The per-student transaction advisory lock serializes this with late-fee ledger
-- reconciliation and concurrent obligation creation. Repeated invocations are
-- idempotent because payment_unallocated_minor and obligation_outstanding_minor
-- always account for existing (including reversal) allocation rows.

create or replace function public.auto_allocate_student_credit_after_obligation_insert()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_payment record;
  v_obligation record;
  v_payment_remaining bigint;
  v_allocation bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended(new.student_id::text, 20261229));

  for v_payment in
    select p.id
    from public.payments p
    where p.student_id = new.student_id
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
      where o.student_id = new.student_id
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
      end if;
    end loop;
  end loop;

  return new;
end
$function$;

revoke all on function public.auto_allocate_student_credit_after_obligation_insert() from public, anon, authenticated;

drop trigger if exists obligations_auto_allocate_student_credit on public.obligations;

create trigger obligations_auto_allocate_student_credit
after insert on public.obligations
for each row
execute function public.auto_allocate_student_credit_after_obligation_insert();
