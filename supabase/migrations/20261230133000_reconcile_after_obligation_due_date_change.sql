-- Moving an instalment deadline decides whether a late fee applies, but the
-- function only moved the date: a fee assessed before the move stayed behind, and
-- a deadline pushed into the future left the student still owing the fee. This
-- adds the late-fee reconciliation (and the credit reallocation that follows it)
-- after the due date changes, matching record_confirmed_payment and
-- reverse_confirmed_payment.
--
-- public.admin_update_student_obligation_due_date exists in production and in no
-- repository migration, so the body below is the live definition captured with
-- pg_get_functiondef() on 2026-12-30 with those two statements added. Nothing
-- else in the function is changed.

begin;

CREATE OR REPLACE FUNCTION public.admin_update_student_obligation_due_date(p_student_id uuid, p_obligation_id uuid, p_due_at date, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('edit_payment_schedule');
  v_old date;
begin
  if p_due_at is null or coalesce(trim(p_reason),'')='' then
    raise exception 'New due date and reason are required';
  end if;
  select due_at into v_old
  from public.obligations
  where id=p_obligation_id and student_id=p_student_id and obligation_type='instalment'
  for update;
  if not found then raise exception 'Student instalment not found'; end if;
  update public.obligations set due_at=p_due_at where id=p_obligation_id;
  perform public.write_audit('student_obligation_deadline_changed','obligation',p_obligation_id::text,trim(p_reason),
    jsonb_build_object('due_at',v_old),jsonb_build_object('due_at',p_due_at),null,
    jsonb_build_object('student_id',p_student_id));

  -- The deadline is what decides whether this instalment carries a late fee, so
  -- re-run the same reconciliation record_confirmed_payment and
  -- reverse_confirmed_payment call, then land any credit the fee release freed.
  perform private.reconcile_student_late_fees(p_student_id);
  perform public.allocate_student_credit_oldest_first_internal(p_student_id);
end
$function$;

insert into supabase_migrations.schema_migrations(version,name)
values('20261230133000','reconcile_after_obligation_due_date_change')
on conflict (version) do nothing;

commit;
