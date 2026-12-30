-- Opening a student profile is an event worth logging. Loading a page that
-- needs every student's numbers is not: the money page fetched a dossier for
-- each student, so the activity log claimed five profiles had been opened
-- when the committee had only looked at the money page.
--
-- The default is now to stay quiet: only a deliberate open asks to be logged.
-- Any page that needs every student's numbers therefore writes nothing.

begin;

drop function if exists public.admin_get_student_dossier(uuid, boolean);

CREATE OR REPLACE FUNCTION public.admin_get_student_dossier(p_student_id uuid, p_audit boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('view_financial_records');
  v_result jsonb;
begin
  perform 1 from public.get_student_money_ledger(p_student_id);

  select jsonb_build_object(
    'student',jsonb_build_object(
      'id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,
      'is_active',s.is_active,'profile_id',p.id,'full_name',p.full_name,'email',p.email,'account_active',p.is_active
    ),
    'payments',coalesce((
      select jsonb_agg(to_jsonb(pay) order by pay.payment_date desc,pay.created_at desc)
      from public.payments pay where pay.student_id=s.id
    ),'[]'::jsonb),
    'available_credit_minor',coalesce((
      select sum(public.payment_unallocated_minor(pay.id))
      from public.payments pay where pay.student_id=s.id and pay.status='confirmed'
    ),0),
    'obligations',coalesce((
      select jsonb_agg(jsonb_build_object(
        'obligation',to_jsonb(o),
        'outstanding_minor',public.obligation_outstanding_minor(o.id),
        'allocations',(select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at),'[]'::jsonb) from public.payment_allocations a where a.obligation_id=o.id),
        'waivers',(select coalesce(jsonb_agg(jsonb_build_object(
          'waiver',to_jsonb(w),
          'reinstatements',(select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at),'[]'::jsonb) from public.obligation_waiver_reinstatements r where r.waiver_id=w.id)
        ) order by w.created_at),'[]'::jsonb) from public.obligation_waivers w where w.obligation_id=o.id)
      ) order by o.due_at desc)
      from public.obligations o where o.student_id=s.id
    ),'[]'::jsonb),
    'proofs',coalesce((
      select jsonb_agg(to_jsonb(pr) order by pr.submitted_at desc)
      from public.payment_proofs pr where pr.student_id=s.id
    ),'[]'::jsonb)
  )
  into v_result
  from public.students s
  left join public.profiles p on p.id=s.profile_id
  where s.id=p_student_id;

  if v_result is null then raise exception 'Student not found'; end if;
  if p_audit then
    perform public.write_audit('student_dossier_viewed','student',p_student_id::text,null,null,null);
  end if;
  return v_result;
end
$function$;

REVOKE ALL ON FUNCTION public.admin_get_student_dossier(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_get_student_dossier(uuid,boolean) TO authenticated;

commit;
