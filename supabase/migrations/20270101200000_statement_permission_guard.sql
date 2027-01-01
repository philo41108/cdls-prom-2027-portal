-- The Statement is its own permission.
--
-- Before this, nothing checked view_statement: the page and its bulk ledger
-- read were both gated on view_financial_records, so a committee member with
-- financial records could open the Statement even with the permission off.
--
-- What changes:
--   1. get_student_money_ledger keeps serving one student (view_financial_records
--      or the student themself), but the all-students read now needs
--      view_statement. That all-students read exists only to build the Statement.
--   2. admin_student_directory reconciles late fees itself instead of pulling the
--      all-students ledger, so it keeps working for financial-only accounts.
--   3. A dedicated statement function requires view_statement and returns the
--      money movement rows the page shows.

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
    if not public.has_permission('view_statement') then
      raise exception 'Permission denied: view_statement' using errcode = '42501';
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
      and (public.has_permission('view_financial_records') or public.has_permission('view_statement') or s.id=public.current_student_id())
    order by s.id
  loop
    perform private.reconcile_student_late_fees(v_student);
  end loop;

  return query
  with selected_students as (
    select s.id, s.student_number
    from public.students s
    where (p_student_id is null or s.id=p_student_id)
      and (public.has_permission('view_financial_records') or public.has_permission('view_statement') or s.id=public.current_student_id())
  ),
  raw_entries as (
    select
      p.student_id as sid,
      (p.payment_date::timestamp at time zone 'Africa/Cairo') as occurred_at,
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

CREATE OR REPLACE FUNCTION public.admin_student_directory()
 RETURNS TABLE(student_id uuid, profile_id uuid, full_name text, email text, student_number text, package_fee_minor bigint, is_active boolean, profile_active boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.require_permission('view_students');
  if public.has_permission('view_financial_records') then
    perform private.reconcile_student_late_fees(s.id) from public.students s;
  end if;
  return query
    select s.id,s.profile_id,p.full_name,p.email,s.student_number,
           s.package_fee_minor,s.is_active,coalesce(p.is_active,false)
    from public.students s
    left join public.profiles p on p.id=s.profile_id
    order by p.full_name nulls last,s.student_number;
end
$function$;

-- The Statement's own read: money in and money out across every student.
create or replace function public.admin_committee_statement()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.require_permission('view_statement');
begin
  -- Opening the Statement reconciles late fees, the same as a ledger read does.
  perform private.reconcile_student_late_fees(s.id) from public.students s;

  return jsonb_build_object('entries', coalesce((
    select jsonb_agg(jsonb_build_object(
             'entry_id', e.entry_id,
             'date', e.occurred_at,
             'type', e.entry_type,
             'description', e.description,
             'amount_minor', e.amount_minor,
             'student_id', e.sid,
             'student_number', s.student_number,
             'student_name', p.full_name
           ) order by e.occurred_at, e.ordering, e.entry_id)
    from (
      select p.student_id as sid,
             (p.payment_date::timestamp at time zone 'Africa/Cairo') as occurred_at,
             case when p.status::text = 'reversal' then 'payment_reversal' else 'payment' end as entry_type,
             p.id as entry_id,
             coalesce(p.notes, p.payment_reference,
                      case when p.status::text = 'reversal' then 'Payment reversal' else 'Confirmed payment' end) as description,
             p.amount_minor::bigint as amount_minor,
             10 as ordering
      from public.payments p
      where p.status::text in ('confirmed','reversal')
      union all
      select r.student_id,
             r.created_at,
             'payment_refund',
             r.id,
             coalesce(nullif(trim(r.reason),''),'Student refund'),
             -r.amount_minor::bigint,
             15
      from public.payment_refunds r
    ) e
    join public.students s on s.id = e.sid
    left join public.profiles p on p.id = s.profile_id
  ), '[]'::jsonb));
end $function$;

revoke all on function public.admin_committee_statement() from public, anon;
grant execute on function public.admin_committee_statement() to authenticated;
