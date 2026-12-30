-- Reallocate student wallet credit whenever allocations are released.
-- Based on the production restore point:
-- supabase/restore/2026-12-29-money-functions.sql
-- CREATE OR REPLACE preserves the existing function ACLs.
-- No table triggers are added; reallocation is explicit and student-scoped.

begin;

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
 if least(p_amount_minor,v_allocated)>0 then
  perform public.allocate_student_credit_oldest_first_internal(v_ob.student_id);
 end if;
 return v_waiver;
end $function$;

CREATE OR REPLACE FUNCTION public.reverse_confirmed_payment(p_payment_id uuid, p_reason text)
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

  select * into v_payment
  from public.payments
  where id=p_payment_id
  for update;

  if not found or v_payment.status<>'confirmed' then
    raise exception 'Confirmed payment not found';
  end if;
  if exists(select 1 from public.payments where reverses_payment_id=p_payment_id) then
    raise exception 'Payment already reversed';
  end if;

  perform 1 from public.students where id=v_payment.student_id for update;

  insert into public.payments(
    student_id,status,amount_minor,payment_method,payment_reference,
    payment_date,notes,reverses_payment_id,recorded_by
  )
  values(
    v_payment.student_id,'reversal',-v_payment.amount_minor,v_payment.payment_method,
    v_payment.payment_reference,current_date,'Reversal: '||trim(p_reason),v_payment.id,v_actor
  )
  returning id into v_reversal;

  for v_alloc in
    select a.id,a.obligation_id,
      a.amount_minor+coalesce((
        select sum(ra.amount_minor)
        from public.payment_allocations ra
        where ra.reverses_allocation_id=a.id
      ),0) as net_amount
    from public.payment_allocations a
    where a.payment_id=p_payment_id
    order by a.created_at,a.id
    for update
  loop
    if v_alloc.net_amount>0 then
      insert into public.payment_allocations(payment_id,obligation_id,amount_minor,reverses_allocation_id)
      values(v_reversal,v_alloc.obligation_id,-v_alloc.net_amount,v_alloc.id);
    end if;
  end loop;

  perform public.write_audit(
    'payment_reversed','payment',p_payment_id::text,trim(p_reason),
    jsonb_build_object('amount_minor',v_payment.amount_minor),
    jsonb_build_object('reversal_payment_id',v_reversal,'reversed_amount_minor',v_payment.amount_minor)
  );
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  return v_reversal;
end
$function$;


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
  v_credit_released boolean:=false;
  v_deleted_allocations bigint:=0;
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
          select sum(a.amount_minor+coalesce((select sum(ra.amount_minor) from public.payment_allocations ra where ra.reverses_allocation_id=a.id),0))
          from public.payment_allocations a join public.payments p on p.id=a.payment_id
          where a.obligation_id=v_parent.id
            and p.status::text='confirmed'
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
        get diagnostics v_deleted_allocations = row_count;
        if v_deleted_allocations>0 then v_credit_released:=true; end if;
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
  if v_credit_released then
    perform public.allocate_student_credit_oldest_first_internal(p_student_id);
  end if;
end
$function$;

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

CREATE OR REPLACE FUNCTION public.admin_delete_deposit_round(p_round_id uuid, p_reason text DEFAULT 'Deposit round deleted'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_super_admin();
  v_round public.deposit_rounds%rowtype;
  v_obligation_ids uuid[];
  v_student_ids uuid[];
  v_allocation_total bigint:=0;
  v_allocation_count integer:=0;
  v_before jsonb;
  v_student_id uuid;
begin
  if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  select * into v_round from public.deposit_rounds where id=p_round_id for update;
  if not found then raise exception 'Deposit round not found'; end if;

  -- Materialize any due late fees before collecting the round's obligations.
  for v_student_id in
    select distinct student_id from public.obligations
    where deposit_round_id=p_round_id order by student_id
  loop
    perform * from public.get_student_money_ledger(v_student_id);
  end loop;

  select coalesce(array_agg(id),'{}'::uuid[]),
         coalesce(array_agg(distinct student_id),'{}'::uuid[])
    into v_obligation_ids,v_student_ids
  from public.obligations where deposit_round_id=p_round_id;

  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_student_ids) x order by x;
  perform 1 from public.obligations where id=any(v_obligation_ids)
  order by student_id,id for update;

  select coalesce(sum(a.amount_minor),0),count(*) into v_allocation_total,v_allocation_count
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids)
     or a.reverses_allocation_id in (
       select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
     );

  v_before:=jsonb_build_object('round',to_jsonb(v_round),'obligation_ids',to_jsonb(v_obligation_ids),
    'student_ids',to_jsonb(v_student_ids),'allocation_rows',v_allocation_count,
    'allocation_net_minor',v_allocation_total);

  -- Reversal allocation rows first because reverses_allocation_id is RESTRICT.
  delete from public.payment_allocations a
  where a.reverses_allocation_id in (
    select base.id from public.payment_allocations base where base.obligation_id=any(v_obligation_ids)
  ) or (a.obligation_id=any(v_obligation_ids) and a.reverses_allocation_id is not null);

  delete from public.payment_allocations where obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (select w.id from public.obligation_waivers w where w.obligation_id=any(v_obligation_ids));
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  -- Late fees are children of instalments, so delete children first.
  delete from public.obligations where id=any(v_obligation_ids) and obligation_type='late_fee';
  delete from public.obligations where id=any(v_obligation_ids);
  delete from public.deposit_rounds where id=p_round_id;

  perform public.write_audit('deposit_round_deleted','deposit_round',p_round_id::text,trim(p_reason),
    v_before,jsonb_build_object('deleted',true,'obligation_count',cardinality(v_obligation_ids),
      'allocation_rows_removed',v_allocation_count,
      'allocation_net_minor_returned_to_credit',v_allocation_total,
      'payments_changed',false,'statement_cash_lines_changed',false));

  for v_student_id in select unnest(v_student_ids) order by 1 loop
    perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  return jsonb_build_object('success',true,'round_id',p_round_id,
    'obligation_count',cardinality(v_obligation_ids),'allocation_rows_removed',v_allocation_count,
    'allocation_net_minor_returned_to_credit',v_allocation_total,'payments_changed',false);
end $function$;


commit;
