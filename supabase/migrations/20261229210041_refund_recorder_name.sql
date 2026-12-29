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
end $function$
;
