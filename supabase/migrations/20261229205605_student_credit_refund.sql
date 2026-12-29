CREATE OR REPLACE FUNCTION public.payment_unallocated_minor(p_payment_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when exists(
   select 1 from public.payments reversal
   where reversal.reverses_payment_id=p.id and reversal.status='reversal'
 )
 then 0::bigint
 else greatest(
   p.amount_minor
   - coalesce((select sum(a.amount_minor) from public.payment_allocations a where a.payment_id=p.id),0)
   - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.payment_id=p.id),0),
   0
 )::bigint end
 from public.payments p
 where p.id=p_payment_id and p.status='confirmed'
$function$;
REVOKE ALL ON FUNCTION public.payment_unallocated_minor(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.student_credit_minor(p_student_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select coalesce(sum(public.payment_unallocated_minor(pay.id)),0)::bigint
 from public.payments pay
 where pay.student_id=p_student_id and pay.status='confirmed'
$function$;
REVOKE ALL ON FUNCTION public.student_credit_minor(uuid) FROM PUBLIC, anon, authenticated;

DROP FUNCTION IF EXISTS public.record_payment_refund(uuid,bigint,text);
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

  select p.full_name into v_name
  from public.students s join public.profiles p on p.id=s.profile_id
  where s.id=p_student_id;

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
REVOKE ALL ON FUNCTION public.record_payment_refund(uuid,bigint,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_payment_refund(uuid,bigint,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_student_refunds(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('view_financial_records');
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id',r.id,'payment_id',r.payment_id,'amount_minor',r.amount_minor,
      'reason',r.reason,'recorded_by',r.recorded_by,'recorded_by_name',r.recorded_by_name,
      'created_at',r.created_at) order by r.created_at desc)
    from public.payment_refunds r where r.student_id=p_student_id
  ),'[]'::jsonb);
end $function$;
REVOKE ALL ON FUNCTION public.admin_student_refunds(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_student_refunds(uuid) TO authenticated;

ALTER TABLE public.payment_refunds DROP CONSTRAINT payment_refunds_payment_id_fkey;
ALTER TABLE public.payment_refunds ADD CONSTRAINT payment_refunds_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES public.payments(id) ON DELETE CASCADE;
ALTER TABLE public.payment_refunds DROP CONSTRAINT payment_refunds_student_id_fkey;
ALTER TABLE public.payment_refunds ADD CONSTRAINT payment_refunds_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.students(id) ON DELETE CASCADE;

CREATE OR REPLACE FUNCTION public.get_student_money_ledger(p_student_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(student_id uuid, student_number text, balance_minor bigint, ledger jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_student uuid;
  v_parent record;
  v_fee record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid := auth.uid();
begin
  if p_student_id is null then
    if not public.has_permission('view_financial_records') then
      raise exception 'Permission denied' using errcode = '42501';
    end if;
  elsif p_student_id is distinct from public.current_student_id()
        and not public.has_permission('view_financial_records') then
    raise exception 'Permission denied' using errcode = '42501';
  end if;

  select nullif(setting_value #>> '{}','null')::date
    into v_grace
  from public.settings
  where setting_key='global_deadline_extension_date';

  for v_student in
    select s.id
    from public.students s
    where (p_student_id is null or s.id=p_student_id)
      and (public.has_permission('view_financial_records') or s.id=public.current_student_id())
    order by s.id
  loop
    perform private.reconcile_student_late_fees(v_student);
  end loop;

  return query
  with selected_students as (
    select s.id, s.student_number
    from public.students s
    where (p_student_id is null or s.id=p_student_id)
      and (public.has_permission('view_financial_records') or s.id=public.current_student_id())
  ),
  raw_entries as (
    select
      p.student_id as sid,
      p.payment_date::timestamp with time zone as occurred_at,
      case when p.status::text='reversal' then 'payment_reversal' else 'payment' end as entry_type,
      p.id as entry_id,
      coalesce(p.notes,p.payment_reference,case when p.status::text='reversal' then 'Payment reversal' else 'Confirmed payment' end) as description,
      p.amount_minor::bigint as amount_minor,
      10 as ordering,
      null::uuid as obligation_id,
      null::bigint as net_waived_minor,
      null::bigint as net_obligation_minor,
      null::bigint as remaining_minor
    from public.payments p
    where p.status::text in ('confirmed','reversal')

    union all

    select
      r.student_id,
      r.created_at,
      'payment_refund'::text,
      r.id,
      coalesce(nullif(trim(r.reason),''),'Student refund'),
      -r.amount_minor::bigint,
      15,
      null::uuid,
      null::bigint,
      null::bigint,
      null::bigint
    from public.payment_refunds r

    union all

    select
      o.student_id,
      o.created_at,
      'obligation'::text,
      o.id,
      o.description,
      -o.amount_minor::bigint,
      20,
      o.id,
      coalesce((
        select sum(greatest(0,w.amount_minor-coalesce((
          select sum(r.amount_minor)
          from public.obligation_waiver_reinstatements r
          where r.waiver_id=w.id
        ),0)))
        from public.obligation_waivers w
        where w.obligation_id=o.id
      ),0)::bigint,
      (
        o.amount_minor-coalesce((
          select sum(greatest(0,w.amount_minor-coalesce((
            select sum(r.amount_minor)
            from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)))
          from public.obligation_waivers w
          where w.obligation_id=o.id
        ),0)
      )::bigint,
      public.obligation_outstanding_minor(o.id)::bigint
    from public.obligations o

    union all

    select
      o.student_id,
      w.created_at,
      'waiver'::text,
      w.id,
      coalesce(w.reason,'Obligation waiver'),
      w.amount_minor::bigint,
      30,
      w.obligation_id,
      null::bigint,
      null::bigint,
      null::bigint
    from public.obligation_waivers w
    join public.obligations o on o.id=w.obligation_id

    union all

    select
      o.student_id,
      r.created_at,
      'waiver_reinstatement'::text,
      r.id,
      coalesce(r.reason,'Waiver reinstatement'),
      -r.amount_minor::bigint,
      40,
      w.obligation_id,
      null::bigint,
      null::bigint,
      null::bigint
    from public.obligation_waiver_reinstatements r
    join public.obligation_waivers w on w.id=r.waiver_id
    join public.obligations o on o.id=w.obligation_id
  ),
  scoped_entries as (
    select e.*
    from raw_entries e
    join selected_students s on s.id=e.sid
  ),
  running as (
    select
      e.*,
      sum(e.amount_minor) over (
        partition by e.sid
        order by e.occurred_at,e.ordering,e.entry_id
        rows between unbounded preceding and current row
      )::bigint as running_balance_minor
    from scoped_entries e
  ),
  grouped as (
    select
      r.sid,
      jsonb_agg(
        jsonb_build_object(
          'date',r.occurred_at,
          'type',r.entry_type,
          'entry_id',r.entry_id,
          'description',r.description,
          'amount_minor',r.amount_minor,
          'obligation_id',r.obligation_id,
          'net_waived_minor',r.net_waived_minor,
          'net_obligation_minor',r.net_obligation_minor,
          'remaining_minor',r.remaining_minor,
          'running_balance_minor',r.running_balance_minor
        )
        order by r.occurred_at,r.ordering,r.entry_id
      ) as ledger,
      (array_agg(r.running_balance_minor order by r.occurred_at desc,r.ordering desc,r.entry_id desc))[1] as balance_minor
    from running r
    group by r.sid
  )
  select
    s.id,
    s.student_number,
    coalesce(g.balance_minor,0)::bigint,
    coalesce(g.ledger,'[]'::jsonb)
  from selected_students s
  left join grouped g on g.sid=s.id
  order by s.student_number;
end
$function$;

CREATE OR REPLACE FUNCTION public.admin_export_financial_data()
 RETURNS jsonb
 LANGUAGE plpgsql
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
  'students',(select coalesce(jsonb_agg(jsonb_build_object(
    'student_id',s.id,'student_number',s.student_number,'name',p.full_name,'email',p.email,
    'account_active',p.is_active,'student_active',s.is_active,'package_fee_minor',s.package_fee_minor
  )),'[]'::jsonb) from public.students s left join public.profiles p on p.id=s.profile_id),

  'student_totals',(select coalesce(jsonb_agg(jsonb_build_object(
    'student_id',s.id,'student_number',s.student_number,'name',p.full_name,
    'package_fee_minor',s.package_fee_minor,
    'total_obligations_minor',coalesce(ob.total_obligations_minor,0),
    'net_paid_minor',coalesce(pay.net_paid_minor,0),
    'net_allocated_minor',coalesce(al.net_allocated_minor,0),
    'outstanding_minor',coalesce(ob.outstanding_minor,0),
    'available_credit_minor',coalesce(pay.available_credit_minor,0)
  ) order by p.full_name,s.student_number),'[]'::jsonb)
  from public.students s
  left join public.profiles p on p.id=s.profile_id
  left join lateral (
    select
      sum(o.amount_minor-coalesce(w.net_waived_minor,0))::bigint as total_obligations_minor,
      sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    left join lateral (
      select sum(greatest(0,x.amount_minor-coalesce((
        select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id
      ),0)))::bigint as net_waived_minor
      from public.obligation_waivers x where x.obligation_id=o.id
    ) w on true
    where o.student_id=s.id
  ) ob on true
  left join lateral (
    select
      coalesce(sum(pay.amount_minor) filter(where pay.status::text in ('confirmed','reversal')),0)::bigint as net_paid_minor,
      coalesce(sum(public.payment_unallocated_minor(pay.id)) filter(where pay.status='confirmed'),0)::bigint as available_credit_minor
    from public.payments pay where pay.student_id=s.id
  ) pay on true
  left join lateral (
    select coalesce(sum(a.amount_minor),0)::bigint as net_allocated_minor
    from public.payment_allocations a join public.obligations o on o.id=a.obligation_id
    where o.student_id=s.id
  ) al on true),

  'obligation_financials',(select coalesce(jsonb_agg(jsonb_build_object(
    'obligation',to_jsonb(o),
    'net_waived_minor',coalesce(w.net_waived_minor,0),
    'allocated_minor',coalesce(a.allocated_minor,0),
    'outstanding_minor',public.obligation_outstanding_minor(o.id)
  ) order by o.student_id,o.due_at,o.created_at),'[]'::jsonb)
  from public.obligations o
  left join lateral (
    select sum(greatest(0,x.amount_minor-coalesce((
      select sum(r.amount_minor) from public.obligation_waiver_reinstatements r where r.waiver_id=x.id
    ),0)))::bigint as net_waived_minor
    from public.obligation_waivers x where x.obligation_id=o.id
  ) w on true
  left join lateral (
    select sum(a.amount_minor)::bigint as allocated_minor
    from public.payment_allocations a where a.obligation_id=o.id
  ) a on true),

  'rounds',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.deposit_rounds r),
  'obligations',(select coalesce(jsonb_agg(to_jsonb(o)),'[]'::jsonb) from public.obligations o),
  'payments',(select coalesce(jsonb_agg(to_jsonb(p)),'[]'::jsonb) from public.payments p),
  'allocations',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.payment_allocations a),
  'waivers',(select coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) from public.obligation_waivers w),
  'waiver_reinstatements',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.obligation_waiver_reinstatements r),
  'proofs',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',pr.id,'student_id',pr.student_id,'resulting_payment_id',pr.resulting_payment_id,
    'submitted_at',pr.submitted_at,'claimed_amount_minor',pr.claimed_amount_minor,
    'status',pr.status,'reviewer_note',pr.reviewer_note,'reviewed_by',pr.reviewed_by,
    'reviewed_at',pr.reviewed_at,'storage_bucket',pr.storage_bucket,'storage_path',pr.storage_path
  )),'[]'::jsonb) from public.payment_proofs pr),
  'refunds',(select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at),'[]'::jsonb) from public.payment_refunds r),
  'money_totals',(select jsonb_build_object(
     'money_in_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.status::text in ('confirmed','reversal')),0),
     'money_out_minor',coalesce((select sum(r.amount_minor) from public.payment_refunds r),0),
     'net_collected_minor',coalesce((select sum(p.amount_minor) from public.payments p where p.status::text in ('confirmed','reversal')),0)-coalesce((select sum(r.amount_minor) from public.payment_refunds r),0)
   )),
  'audit_logs',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.audit_logs a)
 ) into v_result;
 return v_result;
end
$function$;
