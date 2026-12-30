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
