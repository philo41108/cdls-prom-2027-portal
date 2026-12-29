create or replace function public.admin_update_student_extra_charge_amount(
 p_obligation_id uuid,p_amount_minor bigint,p_reason text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare
 v_actor uuid:=public.require_super_admin();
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

 -- When the new amount is lower, release only the excess. Negative allocation
 -- rows reference their original rows, preserving the payment/allocation trail.
 if v_net_allocated>p_amount_minor then
  v_excess:=v_net_allocated-p_amount_minor;
  for v_base in
   select a.id,
     a.amount_minor+coalesce((
      select sum(r.amount_minor)
      from public.payment_allocations r
      where r.reverses_allocation_id=a.id
     ),0) net_amount
   from public.payment_allocations a
   where a.obligation_id=p_obligation_id
     and a.reverses_allocation_id is null
   order by a.created_at desc,a.id desc
   for update
  loop
   exit when v_excess<=0;
   v_release:=least(v_excess,greatest(0,v_base.net_amount));
   if v_release>0 then
    insert into public.payment_allocations(
     payment_id,obligation_id,amount_minor,reverses_allocation_id
    )
    select a.payment_id,a.obligation_id,-v_release,a.id
    from public.payment_allocations a
    where a.id=v_base.id;
    v_excess:=v_excess-v_release;
    v_released:=v_released+v_release;
   end if;
  end loop;
  if v_excess>0 then
   raise exception 'Could not safely release excess allocation for this extra charge';
  end if;
 end if;

 update public.obligations
 set amount_minor=p_amount_minor
 where id=p_obligation_id;

 -- Reallocate all released and previously available credit using the shared
 -- oldest-first wallet allocator. Any remainder stays as student credit.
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
  raise exception 'Extra charge editing unexpectedly changed the student paid total';
 end if;

 -- The complete student wallet must still reconcile: net paid = net allocated + available credit.
 select coalesce(sum(a.amount_minor),0)::bigint
 into v_wallet_allocated_after
 from public.payment_allocations a
 join public.payments p on p.id=a.payment_id
 where p.student_id=v_student_id;
 v_wallet_total_after:=v_wallet_allocated_after+v_credit;
 if v_wallet_total_after is distinct from v_paid_total_after then
  raise exception 'Extra charge edit would leave the student wallet inconsistent: paid total must equal allocated funds plus available credit';
 end if;
 if v_net_allocated_after>p_amount_minor then
  raise exception 'Extra charge allocations exceed the updated amount';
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
  'allocation_policy','retain allocations up to new amount; release excess; reallocate available credit oldest-first'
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
$$;
revoke all on function public.admin_update_student_extra_charge_amount(uuid,bigint,text) from public,anon;
grant execute on function public.admin_update_student_extra_charge_amount(uuid,bigint,text) to authenticated;
