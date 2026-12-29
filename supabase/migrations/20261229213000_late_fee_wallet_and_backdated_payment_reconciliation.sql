-- Wallet semantics for late-fee waivers and backdated payments.
-- A waiver first releases allocations from the fee back to unallocated payment credit.
-- Payment rows, payment dates, and net paid totals are never modified.
-- Recording/approving a payment immediately invokes the same canonical ledger
-- reconciliation used by the sweep, so fees prevented by its payment_date vanish.
create or replace function public.waive_obligation_amount(
 p_obligation_id uuid,
 p_amount_minor bigint,
 p_reason text
) returns uuid
language plpgsql
security definer
set search_path=''
as $function$
declare
 v_actor uuid:=public.require_permission('waive_late_fees');
 v_ob public.obligations%rowtype;
 v_outstanding bigint;
 v_allocated bigint;
 v_release bigint;
 v_take bigint;
 v_waiver uuid;
 v_alloc record;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_reason is null or length(trim(p_reason))=0 then
  raise exception 'Positive waiver and reason required';
 end if;
 select * into v_ob from public.obligations where id=p_obligation_id for update;
 if not found or v_ob.obligation_type<>'late_fee' then
  raise exception 'Only late-fee obligations can be waived';
 end if;
 v_outstanding:=public.obligation_outstanding_minor(p_obligation_id);
 select coalesce(sum(a.amount_minor),0)::bigint into v_allocated
 from public.payment_allocations a
 join public.payments p on p.id=a.payment_id
 where a.obligation_id=p_obligation_id
   and p.status::text in ('confirmed','reversal');
 if p_amount_minor>v_outstanding+v_allocated then
  raise exception 'Waiver exceeds the remaining late-fee amount';
 end if;

 -- Unallocate up to the waived amount. The underlying confirmed payment remains
 -- untouched; reducing its allocation restores exactly that amount as credit.
 v_release:=least(p_amount_minor,v_allocated);
 for v_alloc in
  select a.id,a.amount_minor
  from public.payment_allocations a
  join public.payments p on p.id=a.payment_id
  where a.obligation_id=p_obligation_id
    and p.status='confirmed'
  order by p.payment_date desc,p.created_at desc,a.id desc
  for update of a
 loop
  exit when v_release<=0;
  v_take:=least(v_release,v_alloc.amount_minor);
  if v_take=v_alloc.amount_minor then
   delete from public.payment_allocations where id=v_alloc.id;
  else
   update public.payment_allocations
   set amount_minor=amount_minor-v_take
   where id=v_alloc.id;
  end if;
  v_release:=v_release-v_take;
 end loop;
 if v_release>0 then
  raise exception 'Could not safely release the allocated portion of this late fee';
 end if;

 insert into public.obligation_waivers(obligation_id,amount_minor,reason,created_by)
 values(p_obligation_id,p_amount_minor,trim(p_reason),v_actor)
 returning id into v_waiver;

 perform public.write_audit(
  'late_fee_waived','obligation_waiver',v_waiver::text,trim(p_reason),
  jsonb_build_object('obligation_id',p_obligation_id,'outstanding_before_minor',v_outstanding,
                     'allocated_released_minor',least(p_amount_minor,v_allocated)),
  jsonb_build_object('amount_minor',p_amount_minor,
                     'outstanding_after_minor',public.obligation_outstanding_minor(p_obligation_id),
                     'credit_restored_minor',least(p_amount_minor,v_allocated))
 );
 return v_waiver;
end
$function$;

create or replace function public.record_confirmed_payment(
 p_student_id uuid,
 p_amount_minor bigint,
 p_payment_method public.payment_method,
 p_payment_date date default current_date,
 p_payment_reference text default null,
 p_notes text default null
) returns uuid
language plpgsql
security definer
set search_path=''
as $function$
declare
 v_actor uuid:=public.require_permission('record_payments');
 v_payment uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_student_id is null then
  raise exception 'Student and positive payment amount required';
 end if;
 perform 1 from public.students where id=p_student_id for update;
 if not found then raise exception 'Student not found'; end if;

 insert into public.payments(
  student_id,status,amount_minor,payment_method,payment_reference,
  payment_date,notes,recorded_by
 ) values(
  p_student_id,'confirmed',p_amount_minor,p_payment_method,p_payment_reference,
  coalesce(p_payment_date,current_date),p_notes,v_actor
 ) returning id into v_payment;

 perform public.allocate_payment_oldest_first_internal(v_payment);
 perform public.write_audit(
  'confirmed_payment_recorded','payment',v_payment::text,null,null,
  jsonb_build_object('student_id',p_student_id,'amount_minor',p_amount_minor,
                     'payment_method',p_payment_method,'payment_date',coalesce(p_payment_date,current_date))
 );
 -- Reconcile materialised late fees immediately using payment_date, not entry time.
 perform public.get_student_money_ledger(p_student_id);
 return v_payment;
end
$function$;

create or replace function public.approve_payment_proof(
 p_proof_id uuid,
 p_payment_method public.payment_method,
 p_payment_date date default current_date,
 p_payment_reference text default null,
 p_reviewer_note text default null
) returns uuid
language plpgsql
security definer
set search_path=''
as $function$
declare
 v_actor uuid:=public.require_permission('approve_proofs');
 v_proof public.payment_proofs%rowtype;
 v_payment uuid;
begin
 select * into v_proof from public.payment_proofs where id=p_proof_id for update;
 if not found then raise exception 'Payment proof not found'; end if;
 if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
 perform 1 from public.students where id=v_proof.student_id for update;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(v_proof.student_id,'confirmed',v_proof.claimed_amount_minor,p_payment_method,p_payment_reference,
        coalesce(p_payment_date,current_date),
        concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 update public.payment_proofs
 set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
     reviewed_at=now(),resulting_payment_id=v_payment
 where id=p_proof_id;
 perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
                            jsonb_build_object('status','pending'),
                            jsonb_build_object('status','approved','payment_id',v_payment));
 perform public.get_student_money_ledger(v_proof.student_id);
 return v_payment;
end
$function$;
