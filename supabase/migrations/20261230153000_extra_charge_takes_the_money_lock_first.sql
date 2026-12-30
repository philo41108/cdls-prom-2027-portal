-- 20261230153000_extra_charge_takes_the_money_lock_first.sql
--
-- Defect: admin_add_student_extra_charge locked the student row with no advisory
-- lock at all, then inserted an obligation, whose insert trigger allocates the
-- student's credit and takes the per-student money advisory lock. That is the
-- opposite order to every payment path (advisory lock, then rows), so an extra
-- charge and a payment recorded at the same moment could deadlock.
--
-- This migration takes public.lock_student_money(p_student_id) before the
-- student row lock, so the extra-charge path acquires the same two resources in
-- the same order as everything else. Nothing else in the function changes.
--
-- Depends on public.lock_student_money from the lock-order migration
-- (20261230151500); the guard below refuses to run without it rather than
-- leaving a function that fails at call time.
--
-- Existing data: no row is rewritten and no result changes.

do $guard$
begin
  if not exists(
    select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='lock_student_money'
  ) then
    raise exception 'public.lock_student_money is missing: apply 20261230151500_money_advisory_lock_before_row_locks.sql first';
  end if;
  if position('perform public.lock_student_money(p_student_id);' in pg_get_functiondef('public.admin_add_student_extra_charge(uuid,text,bigint,date,text)'::regprocedure))>0 then
    raise exception 'admin_add_student_extra_charge already takes the money lock';
  end if;
end $guard$;

create or replace function public.admin_add_student_extra_charge(p_student_id uuid, p_description text, p_amount_minor bigint, p_due_at date, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  perform public.lock_student_money(p_student_id);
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

revoke all on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) from public, anon;
grant execute on function public.admin_add_student_extra_charge(uuid,text,bigint,date,text) to authenticated;
