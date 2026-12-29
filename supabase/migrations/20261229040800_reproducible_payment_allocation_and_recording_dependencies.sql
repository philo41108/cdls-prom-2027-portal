-- Track the payment-side allocator and payment recording RPC used by the
-- credit allocation path. These live definitions were previously only in the
-- untracked bootstrap migration, so a migration-only rebuild missed them.

CREATE OR REPLACE FUNCTION public.allocate_payment_oldest_first_internal(p_payment_id uuid)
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
REVOKE ALL ON FUNCTION public.allocate_payment_oldest_first_internal(uuid) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.record_confirmed_payment(
 p_student_id uuid,p_amount_minor bigint,p_payment_method public.payment_method,
 p_payment_date date DEFAULT CURRENT_DATE,p_payment_reference text DEFAULT NULL,
 p_notes text DEFAULT NULL
)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 )
 values(
   p_student_id,'confirmed',p_amount_minor,p_payment_method,p_payment_reference,
   coalesce(p_payment_date,current_date),p_notes,v_actor
 )
 returning id into v_payment;

 perform public.allocate_payment_oldest_first_internal(v_payment);
 perform public.write_audit(
   'confirmed_payment_recorded','payment',v_payment::text,null,null,
   jsonb_build_object(
     'student_id',p_student_id,'amount_minor',p_amount_minor,
     'payment_method',p_payment_method,'payment_date',coalesce(p_payment_date,current_date)
   )
 );
 return v_payment;
end
$function$;
REVOKE ALL ON FUNCTION public.record_confirmed_payment(uuid,bigint,public.payment_method,date,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_confirmed_payment(uuid,bigint,public.payment_method,date,text,text) TO authenticated;
