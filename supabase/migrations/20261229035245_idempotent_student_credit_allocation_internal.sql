-- Extract credit allocation into an idempotent internal routine so it can be
-- safely re-run after obligation creation or from a controlled reconciliation.
-- It consumes only currently unallocated confirmed payments and only currently
-- outstanding obligations, so repeated calls do not duplicate allocations.

create or replace function public.allocate_student_credit_oldest_first_internal(p_student_id uuid)
returns bigint
language plpgsql
security definer
set search_path to ''
as $function$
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

revoke all on function public.allocate_student_credit_oldest_first_internal(uuid) from public, anon, authenticated;

create or replace function public.auto_allocate_student_credit_after_obligation_insert()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  perform public.allocate_student_credit_oldest_first_internal(new.student_id);
  return new;
end
$function$;

revoke all on function public.auto_allocate_student_credit_after_obligation_insert() from public, anon, authenticated;
