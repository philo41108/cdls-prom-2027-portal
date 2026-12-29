-- Enforce one reversal per original payment at the database boundary.
-- The row lock and existence check serialize normal calls; this partial unique
-- index is the final invariant against concurrent duplicate reversal attempts.
CREATE UNIQUE INDEX IF NOT EXISTS one_reversal_per_payment
ON public.payments(reverses_payment_id)
WHERE reverses_payment_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.reverse_confirmed_payment(p_payment_id uuid,p_reason text)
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
begin
  if p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Reversal reason required';
  end if;
  select * into v_payment from public.payments where id=p_payment_id for update;
  if not found or v_payment.status<>'confirmed' then raise exception 'Confirmed payment not found'; end if;
  if exists(select 1 from public.payments where reverses_payment_id=p_payment_id) then raise exception 'Payment already reversed'; end if;
  perform 1 from public.students where id=v_payment.student_id for update;
  insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,reverses_payment_id,recorded_by)
  values(v_payment.student_id,'reversal',-v_payment.amount_minor,v_payment.payment_method,v_payment.payment_reference,current_date,'Reversal: '||trim(p_reason),v_payment.id,v_actor)
  returning id into v_reversal;
  for v_alloc in
    select a.id,a.obligation_id,a.amount_minor+coalesce((select sum(ra.amount_minor) from public.payment_allocations ra where ra.reverses_allocation_id=a.id),0) as net_amount
    from public.payment_allocations a where a.payment_id=p_payment_id order by a.created_at,a.id for update
  loop
    if v_alloc.net_amount>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor,reverses_allocation_id)
      values(v_reversal,v_alloc.obligation_id,-v_alloc.net_amount,v_alloc.id);
    end if;
  end loop;
  perform public.write_audit('payment_reversed','payment',p_payment_id::text,trim(p_reason),jsonb_build_object('amount_minor',v_payment.amount_minor),jsonb_build_object('reversal_payment_id',v_reversal,'reversed_amount_minor',v_payment.amount_minor));
  return v_reversal;
end
$function$;
REVOKE ALL ON FUNCTION public.reverse_confirmed_payment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reverse_confirmed_payment(uuid,text) TO authenticated;
