create or replace function public.edit_deposit_round(
 p_round_id uuid,p_name text,p_description text,p_amount_minor bigint,
 p_due_at date,p_late_fee_minor bigint,p_reason text
) returns void
language plpgsql security definer set search_path=''
as $$
declare
 v_actor uuid:=public.require_super_admin();
 v_round public.deposit_rounds%rowtype;
 v_student record;
 v_ob record;
 v_old_amount bigint;
 v_new_amount bigint;
 v_net_alloc bigint;
 v_excess bigint;
 v_base record;
 v_base_net bigint;
 v_release bigint;
 v_payment record;
 v_credit bigint;
 v_to_allocate bigint;
 v_before jsonb;
 v_after jsonb;
begin
 if p_round_id is null or p_amount_minor is null or p_amount_minor<=0 then
  raise exception 'Round and positive amount are required';
 end if;
 if coalesce(trim(p_name),'')='' or p_due_at is null then
  raise exception 'Round name and due date are required';
 end if;
 if p_late_fee_minor is null or p_late_fee_minor<0 then
  raise exception 'Late fee cannot be negative';
 end if;
 if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;

 select * into v_round from public.deposit_rounds where id=p_round_id for update;
 if not found then raise exception 'Deposit round not found'; end if;

 v_before:=jsonb_build_object('name',v_round.name,'description',v_round.description,
  'amount_minor',v_round.amount_minor,'due_at',v_round.due_at,'late_fee_minor',v_round.late_fee_minor);

 -- Lock all affected students in deterministic order, then their round obligations.
 for v_student in
  select distinct s.id student_id from public.students s
  join public.obligations o on o.student_id=s.id
  where o.deposit_round_id=p_round_id order by s.id
 loop
  perform pg_advisory_xact_lock(hashtextextended(v_student.student_id::text,20261229));
 end loop;

 update public.deposit_rounds set name=trim(p_name),description=nullif(trim(coalesce(p_description,'')), ''),
  amount_minor=p_amount_minor,due_at=p_due_at,late_fee_minor=p_late_fee_minor
 where id=p_round_id;

 for v_ob in
  select o.id,o.student_id,o.amount_minor
  from public.obligations o
  where o.deposit_round_id=p_round_id and o.obligation_type='instalment'
  order by o.student_id,o.id for update
 loop
  v_old_amount:=v_ob.amount_minor;
  v_new_amount:=p_amount_minor;
  select coalesce(sum(a.amount_minor),0) into v_net_alloc
  from public.payment_allocations a where a.obligation_id=v_ob.id;

  if v_net_alloc>v_new_amount then
   v_excess:=v_net_alloc-v_new_amount;
   for v_base in
    select a.id,a.amount_minor + coalesce((select sum(r.amount_minor)
      from public.payment_allocations r where r.reverses_allocation_id=a.id),0) net_amount
    from public.payment_allocations a
    where a.obligation_id=v_ob.id and a.reverses_allocation_id is null
    order by a.created_at desc,a.id desc for update
   loop
    exit when v_excess<=0;
    v_base_net:=greatest(0,v_base.net_amount);
    v_release:=least(v_excess,v_base_net);
    if v_release>0 then
     insert into public.payment_allocations(payment_id,obligation_id,amount_minor,reverses_allocation_id)
     select a.payment_id,a.obligation_id,-v_release,a.id
     from public.payment_allocations a where a.id=v_base.id;
     v_excess:=v_excess-v_release;
    end if;
   end loop;
   if v_excess>0 then raise exception 'Could not release excess allocation for obligation %',v_ob.id; end if;
  end if;

  update public.obligations set amount_minor=v_new_amount,due_at=p_due_at,description=trim(p_name)
  where id=v_ob.id;

  -- Reuse this student's existing unallocated balances against this obligation only.
  select public.obligation_outstanding_minor(v_ob.id) into v_to_allocate;
  if v_to_allocate>0 then
   for v_payment in
    select p.id,p.payment_date,p.created_at
    from public.payments p
    where p.student_id=v_ob.student_id and p.status='confirmed'
    order by p.payment_date,p.created_at,p.id
    for update
   loop
    exit when v_to_allocate<=0;
    v_credit:=public.payment_unallocated_minor(v_payment.id);
    if v_credit>0 then
     v_release:=least(v_credit,v_to_allocate);
     insert into public.payment_allocations(payment_id,obligation_id,amount_minor)
     values(v_payment.id,v_ob.id,v_release);
     v_to_allocate:=v_to_allocate-v_release;
    end if;
   end loop;
  end if;
 end loop;

 -- Keep late-fee obligations attached to their parent, but refresh their due date
 -- only through the existing late-fee reconciliation logic on subsequent ledger reads.
 perform public.write_audit('deposit_round_updated','deposit_round',p_round_id::text,trim(p_reason),
  v_before,jsonb_build_object('name',trim(p_name),'description',nullif(trim(coalesce(p_description,'')), ''),
   'amount_minor',p_amount_minor,'due_at',p_due_at,'late_fee_minor',p_late_fee_minor,
   'allocation_policy','retain up to new obligation amount; release excess to student credit; allocate available credit to increases',
   'payment_rows_changed',false,'paid_totals_changed',false));
end $$;
revoke all on function public.edit_deposit_round(uuid,text,text,bigint,date,bigint,text) from public,anon;
grant execute on function public.edit_deposit_round(uuid,text,text,bigint,date,bigint,text) to authenticated;
