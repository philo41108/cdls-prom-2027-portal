-- Reproducible late-fee reconciliation migration.
-- This migration captures the read-time reconciliation rule currently deployed.
-- Late fees are real obligation rows linked through parent_obligation_id and deposit_round_id.
-- Reconciliation runs when get_student_money_ledger is read; it is NOT a scheduled job.
--
-- Historical scheduler cleanup:
-- The obsolete pg_cron job "prom-2027-late-fee-assessment" (jobid 1,
-- schedule "5 0 * * *") called public.assess_late_fees(current_date).
-- It was removed because manual assessment RPCs are disabled and reconciliation
-- is performed inside get_student_money_ledger. No late-fee cron job is intended.
-- The guarded cleanup below is safe if the job has already been removed.
do $migration$
declare v_job record;
begin
  if to_regclass('cron.job') is not null then
    for v_job in select jobid from cron.job
      where jobname='prom-2027-late-fee-assessment'
         or command ilike '%public.assess_late_fees%'
    loop
      perform cron.unschedule(v_job.jobid);
    end loop;
  end if;
end
$migration$;

-- Function: public.assess_late_fees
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

-- Function: public.assess_student_late_fee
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

-- Function: public.get_student_money_ledger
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
        and public.obligation_outstanding_minor(v_parent.id) > 0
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
$function$;

-- Function: public.preview_late_fee_assessment
CREATE OR REPLACE FUNCTION public.preview_late_fee_assessment(p_as_of_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Late-fee previews are disabled. Fees are reconciled automatically when a student ledger is read.';
end
$function$;
