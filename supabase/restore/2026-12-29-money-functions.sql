-- Production restore point captured 2026-12-29.
-- Exact function definitions captured with pg_get_functiondef().
-- ACL snapshots captured from pg_proc.proacl; explicit ACL restoration follows.
-- Review dependencies and enum/type availability before replaying.
-- public.obligation_outstanding_minor(p_obligation_id uuid)
CREATE OR REPLACE FUNCTION public.obligation_outstanding_minor(p_obligation_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select greatest(
    o.amount_minor
    - coalesce((
        select sum(greatest(
          0,
          w.amount_minor - coalesce((
            select sum(r.amount_minor)
            from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)
        ))
        from public.obligation_waivers w
        where w.obligation_id=o.id
      ),0)
    - coalesce((
        select sum(a.amount_minor)
        from public.payment_allocations a
        where a.obligation_id=o.id
      ),0),
    0
  )::bigint
  from public.obligations o
  where o.id=p_obligation_id
$function$

-- ACL snapshot: {postgres=X/postgres}

-- public.allocate_payment_oldest_first_internal(p_payment_id uuid)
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
$function$

-- ACL snapshot: {postgres=X/postgres}

-- public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text)
CREATE OR REPLACE FUNCTION public.waive_obligation_amount(p_obligation_id uuid, p_amount_minor bigint, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid:=public.require_permission('waive_late_fees');
 v_ob public.obligations%rowtype; v_outstanding bigint; v_allocated bigint;
 v_release bigint; v_take bigint; v_waiver uuid; v_alloc record;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_reason is null or length(trim(p_reason))=0 then raise exception 'Positive waiver and reason required'; end if;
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
 return v_waiver;
end $function$

-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

-- public.approve_payment_proof(p_proof_id uuid, p_payment_method payment_method, p_payment_date date, p_payment_reference text, p_reviewer_note text)
CREATE OR REPLACE FUNCTION public.approve_payment_proof(p_proof_id uuid, p_payment_method payment_method, p_payment_date date DEFAULT CURRENT_DATE, p_payment_reference text DEFAULT NULL::text, p_reviewer_note text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('approve_proofs'); v_proof public.payment_proofs%rowtype; v_payment uuid;
begin
 select * into v_proof from public.payment_proofs where id=p_proof_id for update;
 if not found then raise exception 'Payment proof not found'; end if;
 if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
 perform 1 from public.students where id=v_proof.student_id for update;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(v_proof.student_id,'confirmed',v_proof.claimed_amount_minor,p_payment_method,p_payment_reference,
 coalesce(p_payment_date,current_date),
 concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 update public.payment_proofs set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
 reviewed_at=now(),resulting_payment_id=v_payment where id=p_proof_id;
 perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
 jsonb_build_object('status','pending'),jsonb_build_object('status','approved','payment_id',v_payment));
 perform private.reconcile_student_late_fees(v_proof.student_id);
 return v_payment;
end
$function$

-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

-- public.get_student_money_ledger(p_student_id uuid)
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
    perform pg_advisory_xact_lock(hashtextextended(v_student::text, 20261229));

    for v_parent in
      select o.*
      from public.obligations o
      where o.student_id=v_student
        and o.obligation_type='instalment'
      order by o.id
      for update
    loop
      select coalesce(dr.late_fee_minor,0)
        into v_fee_minor
      from public.deposit_rounds dr
      where dr.id=v_parent.deposit_round_id;

      v_overdue :=
        (v_grace is null or current_date > v_grace)
        and current_date > v_parent.due_at
        and greatest(
          v_parent.amount_minor
          - coalesce((
              select sum(greatest(0,w.amount_minor-coalesce((
                select sum(r.amount_minor)
                from public.obligation_waiver_reinstatements r
                where r.waiver_id=w.id
              ),0)))
              from public.obligation_waivers w
              where w.obligation_id=v_parent.id
            ),0)
          - coalesce((
              select sum(a.amount_minor)
              from public.payment_allocations a
              join public.payments p on p.id=a.payment_id
              where a.obligation_id=v_parent.id
                and p.status::text in ('confirmed','reversal')
                and p.payment_date <= v_parent.due_at
            ),0),
          0
        ) > 0
        and coalesce(v_fee_minor,0) > 0;

      if v_overdue then
        select o.id
          into v_fee
        from public.obligations o
        where o.student_id=v_student
          and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.created_at,o.id
        limit 1
        for update;

        if v_fee.id is null then
          insert into public.obligations(
            student_id,deposit_round_id,obligation_type,parent_obligation_id,
            description,amount_minor,due_at,created_by
          )
          values(
            v_student,v_parent.deposit_round_id,'late_fee',v_parent.id,
            'Late fee: '||v_parent.description,v_fee_minor,current_date,v_actor
          )
          returning id into v_fee.id;

          perform public.write_audit(
            'automatic_late_fee_assessed','obligation',v_fee.id::text,
            null,null,
            jsonb_build_object('student_id',v_student,'parent_obligation_id',v_parent.id,'amount_minor',v_fee_minor)
          );
        end if;
      else
        for v_fee in
          select o.id
          from public.obligations o
          where o.student_id=v_student
            and o.obligation_type='late_fee'
            and o.parent_obligation_id=v_parent.id
          order by o.id
          for update
        loop
          if exists(select 1 from public.obligations child where child.parent_obligation_id=v_fee.id) then
            raise exception 'Cannot remove automatic late fee % because another obligation depends on it',v_fee.id;
          end if;

          delete from public.payment_allocations
          where obligation_id=v_fee.id;

          delete from public.obligation_waiver_reinstatements r
          using public.obligation_waivers w
          where r.waiver_id=w.id and w.obligation_id=v_fee.id;

          delete from public.obligation_waivers
          where obligation_id=v_fee.id;

          perform public.write_audit(
            'automatic_late_fee_removed','obligation',v_fee.id::text,
            null,null,
            jsonb_build_object('student_id',v_student,'parent_obligation_id',v_parent.id,'reason','parent_no_longer_overdue')
          );

          delete from public.obligations where id=v_fee.id;
        end loop;
      end if;
    end loop;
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
$function$

-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

-- private.reconcile_student_late_fees(p_student_id uuid)
CREATE OR REPLACE FUNCTION private.reconcile_student_late_fees(p_student_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_parent record;
  v_fee record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid:=auth.uid();
begin
  if p_student_id is null then
    raise exception 'Student id is required';
  end if;

  select nullif(setting_value #>> '{}','null')::date
    into v_grace
  from public.settings
  where setting_key='global_deadline_extension_date';

  perform pg_advisory_xact_lock(hashtextextended(p_student_id::text,20261229));

  for v_parent in
    select o.* from public.obligations o
    where o.student_id=p_student_id and o.obligation_type='instalment'
    order by o.id for update
  loop
    select coalesce(dr.late_fee_minor,0) into v_fee_minor
    from public.deposit_rounds dr where dr.id=v_parent.deposit_round_id;

    v_overdue :=
      (v_grace is null or current_date>v_grace)
      and current_date>v_parent.due_at
      and greatest(
        v_parent.amount_minor
        -coalesce((
          select sum(greatest(0,w.amount_minor-coalesce((
            select sum(r.amount_minor) from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)))
          from public.obligation_waivers w where w.obligation_id=v_parent.id
        ),0)
        -coalesce((
          select sum(a.amount_minor)
          from public.payment_allocations a join public.payments p on p.id=a.payment_id
          where a.obligation_id=v_parent.id
            and p.status::text in ('confirmed','reversal')
            and p.payment_date<=v_parent.due_at
        ),0),
        0
      )>0
      and coalesce(v_fee_minor,0)>0;

    if v_overdue then
      select o.id into v_fee from public.obligations o
      where o.student_id=p_student_id and o.obligation_type='late_fee'
        and o.parent_obligation_id=v_parent.id
      order by o.created_at,o.id limit 1 for update;

      if v_fee.id is null then
        insert into public.obligations(
          student_id,deposit_round_id,obligation_type,parent_obligation_id,
          description,amount_minor,due_at,created_by
        ) values(
          p_student_id,v_parent.deposit_round_id,'late_fee',v_parent.id,
          'Late fee: '||v_parent.description,v_fee_minor,current_date,v_actor
        ) returning id into v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_assessed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'amount_minor',v_fee_minor)
        );
      end if;
    else
      for v_fee in
        select o.id from public.obligations o
        where o.student_id=p_student_id and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.id for update
      loop
        if exists(select 1 from public.obligations child where child.parent_obligation_id=v_fee.id) then
          raise exception 'Cannot remove automatic late fee % because another obligation depends on it',v_fee.id;
        end if;

        delete from public.payment_allocations where obligation_id=v_fee.id;
        delete from public.obligation_waiver_reinstatements r
        using public.obligation_waivers w
        where r.waiver_id=w.id and w.obligation_id=v_fee.id;
        delete from public.obligation_waivers where obligation_id=v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_removed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'reason','parent_no_longer_overdue')
        );
        delete from public.obligations where id=v_fee.id;
      end loop;
    end if;
  end loop;
end
$function$

-- ACL snapshot: {postgres=X/postgres}

-- public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date, p_payment_reference text, p_notes text)
CREATE OR REPLACE FUNCTION public.record_confirmed_payment(p_student_id uuid, p_amount_minor bigint, p_payment_method payment_method, p_payment_date date DEFAULT CURRENT_DATE, p_payment_reference text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('record_payments'); v_payment uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_student_id is null then raise exception 'Student and positive payment amount required'; end if;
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
$function$

-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

-- ACL restoration matching captured pg_proc.proacl:
REVOKE ALL ON FUNCTION public.obligation_outstanding_minor(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.allocate_payment_oldest_first_internal(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.reconcile_student_late_fees(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_student_money_ledger(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_student_money_ledger(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.waive_obligation_amount(uuid,bigint,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.waive_obligation_amount(uuid,bigint,text) TO authenticated;
REVOKE ALL ON FUNCTION public.record_confirmed_payment(uuid,bigint,public.payment_method,date,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_confirmed_payment(uuid,bigint,public.payment_method,date,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.approve_payment_proof(uuid,public.payment_method,date,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.approve_payment_proof(uuid,public.payment_method,date,text,text) TO authenticated;

-- Late-fee sweep / manual entry points captured from production.
CREATE OR REPLACE FUNCTION public.assess_late_fees(p_as_of_date date DEFAULT CURRENT_DATE)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;
-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

CREATE OR REPLACE FUNCTION public.assess_student_late_fee(p_student_id uuid, p_parent_obligation_id uuid, p_as_of_date date)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
begin
  raise exception 'Manual late-fee assessment is disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;
-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}

CREATE OR REPLACE FUNCTION public.preview_late_fee_assessment(p_as_of_date date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
begin
  raise exception 'Late-fee previews are disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;
-- ACL snapshot: {postgres=X/postgres,authenticated=X/postgres}
