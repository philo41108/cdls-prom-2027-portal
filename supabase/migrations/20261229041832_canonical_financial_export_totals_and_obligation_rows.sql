-- Rebuild finance export data around the same canonical outstanding and credit
-- helpers used by the student dossier. Include every obligation type and net
-- waiver amounts after reinstatements so exports reconcile to on-screen totals.
CREATE OR REPLACE FUNCTION public.admin_export_financial_data()
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('view_reports');
 v_result jsonb;
begin
 if public.has_permission('view_financial_records') then
   perform count(*) from public.get_student_money_ledger(null);
 end if;
 select jsonb_build_object(
  'students',(select coalesce(jsonb_agg(jsonb_build_object('student_id',s.id,'student_number',s.student_number,'name',p.full_name,'email',p.email,'account_active',p.is_active,'student_active',s.is_active,'package_fee_minor',s.package_fee_minor)),'[]'::jsonb) from public.students s left join public.profiles p on p.id=s.profile_id),
  'student_totals',(select coalesce(jsonb_agg(jsonb_build_object('student_id',s.id,'student_number',s.student_number,'name',p.full_name,'package_fee_minor',s.package_fee_minor,'total_obligations_minor',coalesce(ob.total_obligations_minor,0),'net_paid_minor',coalesce(pay.net_paid_minor,0),'net_allocated_minor',coalesce(al.net_allocated_minor,0),'outstanding_minor',coalesce(ob.outstanding_minor,0),'available_credit_minor',coalesce(pay.available_credit_minor,0)) order by p.full_name,s.student_number),'[]'::jsonb)
   from public.students s left join public.profiles p on p.id=s.profile_id
   left join lateral (
    select sum(o.amount_minor-coalesce(w.net_waived_minor,0))::bigint as total_obligations_minor,sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    left join lateral (
     select sum(greatest(0,x.amount_minor-coalesce((select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id),0)))::bigint as net_waived_minor
     from public.obligation_waivers x where x.obligation_id=o.id
    ) w on true where o.student_id=s.id
   ) ob on true
   left join lateral (
    select coalesce(sum(pay.amount_minor) filter(where pay.status::text in ('confirmed','reversal')),0)::bigint as net_paid_minor,coalesce(sum(public.payment_unallocated_minor(pay.id)) filter(where pay.status='confirmed'),0)::bigint as available_credit_minor
    from public.payments pay where pay.student_id=s.id
   ) pay on true
   left join lateral (
    select coalesce(sum(a.amount_minor),0)::bigint as net_allocated_minor
    from public.payment_allocations a join public.obligations o on o.id=a.obligation_id where o.student_id=s.id
   ) al on true),
  'obligation_financials',(select coalesce(jsonb_agg(jsonb_build_object('obligation',to_jsonb(o),'net_waived_minor',coalesce(w.net_waived_minor,0),'allocated_minor',coalesce(a.allocated_minor,0),'outstanding_minor',public.obligation_outstanding_minor(o.id)) order by o.student_id,o.due_at,o.created_at),'[]'::jsonb)
   from public.obligations o
   left join lateral (
    select sum(greatest(0,x.amount_minor-coalesce((select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id),0)))::bigint as net_waived_minor
    from public.obligation_waivers x where x.obligation_id=o.id
   ) w on true
   left join lateral (select sum(a.amount_minor)::bigint as allocated_minor from public.payment_allocations a where a.obligation_id=o.id) a on true),
  'rounds',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.deposit_rounds r),
  'obligations',(select coalesce(jsonb_agg(to_jsonb(o)),'[]'::jsonb) from public.obligations o),
  'payments',(select coalesce(jsonb_agg(to_jsonb(p)),'[]'::jsonb) from public.payments p),
  'allocations',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.payment_allocations a),
  'waivers',(select coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) from public.obligation_waivers w),
  'waiver_reinstatements',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.obligation_waiver_reinstatements r),
  'proofs',(select coalesce(jsonb_agg(jsonb_build_object('id',pr.id,'student_id',pr.student_id,'resulting_payment_id',pr.resulting_payment_id,'submitted_at',pr.submitted_at,'claimed_amount_minor',pr.claimed_amount_minor,'status',pr.status,'reviewer_note',pr.reviewer_note,'reviewed_by',pr.reviewed_by,'reviewed_at',pr.reviewed_at,'storage_bucket',pr.storage_bucket,'storage_path',pr.storage_path)),'[]'::jsonb) from public.payment_proofs pr),
  'audit_logs',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.audit_logs a)
 ) into v_result;
 return v_result;
end
$function$;
