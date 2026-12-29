-- Add a one-student extra charge as a real obligation, not a payment.
-- The obligations insert trigger applies any available confirmed-payment credit
-- immediately and writes allocations to payment_allocations.
create or replace function public.admin_add_student_extra_charge(
  p_student_id uuid,
  p_description text,
  p_amount_minor bigint,
  p_due_at date,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid := public.require_permission('record_payments');
  v_obligation uuid;
begin
  if p_student_id is null
     or p_description is null or length(trim(p_description))=0
     or p_amount_minor is null or p_amount_minor<=0
     or p_due_at is null
     or p_reason is null or length(trim(p_reason))=0 then
    raise exception 'Student, description, positive amount, due date and reason are required';
  end if;

  perform 1 from public.students where id=p_student_id and is_active for update;
  if not found then raise exception 'Active student not found'; end if;

  insert into public.obligations(
    student_id,deposit_round_id,obligation_type,parent_obligation_id,
    description,amount_minor,due_at,created_by
  )
  values(
    p_student_id,null,'adjustment',null,trim(p_description),p_amount_minor,p_due_at,v_actor
  )
  returning id into v_obligation;

  perform public.write_audit(
    'student_extra_charge_created','obligation',v_obligation::text,
    null,null,
    jsonb_build_object(
      'student_id',p_student_id,'description',trim(p_description),
      'amount_minor',p_amount_minor,'due_at',p_due_at,'reason',trim(p_reason)
    )
  );

  return v_obligation;
end
$function$;

revoke all on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) from public,anon;
grant execute on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) to authenticated;
