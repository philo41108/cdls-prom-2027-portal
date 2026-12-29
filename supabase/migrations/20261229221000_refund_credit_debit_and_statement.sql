-- Refund accounting follow-up.
-- Refunds debit the student's aggregate available credit oldest-first and appear
-- as negative entries in the statement ledger. The original payment cap remains.
-- Permanent student deletion removes refund rows explicitly; immutable audit rows remain.

create table if not exists public.payment_refund_credit_allocations (
  id uuid primary key default gen_random_uuid(),
  refund_id uuid not null references public.payment_refunds(id) on delete cascade,
  credit_payment_id uuid not null references public.payments(id) on delete cascade,
  amount_minor bigint not null check (amount_minor > 0),
  created_at timestamptz not null default now(),
  unique (refund_id, credit_payment_id)
);
create index if not exists payment_refund_credit_allocations_payment_idx
  on public.payment_refund_credit_allocations(credit_payment_id);
alter table public.payment_refund_credit_allocations enable row level security;
revoke all on public.payment_refund_credit_allocations from public, anon, authenticated;

create or replace function public.payment_unallocated_minor(p_payment_id uuid)
returns bigint
language sql stable security definer set search_path=''
as $function$
  select case when exists (
    select 1 from public.payments reversal
    where reversal.reverses_payment_id = p.id
      and reversal.status = 'reversal'
  ) then 0::bigint
  else greatest(
    p.amount_minor
      - coalesce((
          select sum(a.amount_minor)
          from public.payment_allocations a
          where a.payment_id = p.id
        ), 0)
      - coalesce((
          select sum(d.amount_minor)
          from public.payment_refund_credit_allocations d
          where d.credit_payment_id = p.id
        ), 0),
    0
  )::bigint end
  from public.payments p
  where p.id = p_payment_id and p.status = 'confirmed'
$function$;

create or replace function public.record_payment_refund(
  p_payment_id uuid,
  p_amount_minor bigint,
  p_reason text
) returns uuid
language plpgsql security definer set search_path=''
as $function$
declare
  v_actor uuid := public.require_permission('reverse_payments');
  v_actor_name text;
  v_student_id uuid;
  v_payment public.payments%rowtype;
  v_refunded bigint;
  v_refund_id uuid;
  v_credit_before bigint;
  v_credit_after bigint;
  v_remaining bigint;
  v_available bigint;
  v_debit bigint;
  v_credit_payment record;
  v_credit_debits jsonb := '[]'::jsonb;
begin
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'Refund amount must be positive';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Refund reason required';
  end if;

  select p.student_id into v_student_id
  from public.payments p where p.id = p_payment_id;
  if v_student_id is null then
    raise exception 'Confirmed original payment not found';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_student_id::text, 20261229));
  perform 1 from public.students s where s.id = v_student_id for update;

  select * into v_payment
  from public.payments p
  where p.id = p_payment_id
  for update;

  if not found
     or v_payment.student_id is distinct from v_student_id
     or v_payment.status <> 'confirmed'
     or v_payment.reverses_payment_id is not null then
    raise exception 'Confirmed original payment not found';
  end if;

  if exists (
    select 1 from public.payments r
    where r.reverses_payment_id = v_payment.id
      and r.status = 'reversal'
  ) then
    raise exception 'A reversed payment cannot be refunded';
  end if;

  perform p.id
  from public.payments p
  where p.student_id = v_student_id and p.status = 'confirmed'
  order by p.payment_date, p.created_at, p.id
  for update;

  select coalesce(sum(r.amount_minor), 0)::bigint into v_refunded
  from public.payment_refunds r
  where r.payment_id = v_payment.id;

  if p_amount_minor > v_payment.amount_minor - v_refunded then
    raise exception 'Refund exceeds remaining refundable amount';
  end if;

  select coalesce(sum(public.payment_unallocated_minor(p.id)), 0)::bigint
    into v_credit_before
  from public.payments p
  where p.student_id = v_student_id and p.status = 'confirmed';

  if p_amount_minor > v_credit_before then
    raise exception 'Refund exceeds the student available credit';
  end if;

  select p.full_name into v_actor_name
  from public.profiles p where p.id = v_actor;
  if v_actor_name is null then
    raise exception 'Could not identify the committee member recording this refund';
  end if;

  insert into public.payment_refunds(
    payment_id, student_id, amount_minor, reason, recorded_by, recorded_by_name
  ) values (
    v_payment.id, v_student_id, p_amount_minor, trim(p_reason), v_actor, v_actor_name
  )
  returning id into v_refund_id;

  v_remaining := p_amount_minor;
  for v_credit_payment in
    select p.id
    from public.payments p
    where p.student_id = v_student_id and p.status = 'confirmed'
    order by p.payment_date, p.created_at, p.id
  loop
    exit when v_remaining = 0;
    v_available := public.payment_unallocated_minor(v_credit_payment.id);
    if v_available > 0 then
      v_debit := least(v_available, v_remaining);
      insert into public.payment_refund_credit_allocations(
        refund_id, credit_payment_id, amount_minor
      ) values (v_refund_id, v_credit_payment.id, v_debit);
      v_credit_debits := v_credit_debits || jsonb_build_array(
        jsonb_build_object(
          'credit_payment_id', v_credit_payment.id,
          'amount_minor', v_debit
        )
      );
      v_remaining := v_remaining - v_debit;
    end if;
  end loop;

  if v_remaining <> 0 then
    raise exception 'Refund credit allocation did not reconcile';
  end if;

  select coalesce(sum(public.payment_unallocated_minor(p.id)), 0)::bigint
    into v_credit_after
  from public.payments p
  where p.student_id = v_student_id and p.status = 'confirmed';

  if v_credit_after <> v_credit_before - p_amount_minor then
    raise exception 'Refund credit balance did not reconcile';
  end if;

  perform public.write_audit(
    'payment_refund_recorded',
    'payment_refund',
    v_refund_id::text,
    trim(p_reason),
    jsonb_build_object(
      'available_credit_minor', v_credit_before,
      'payment_refundable_minor', v_payment.amount_minor - v_refunded
    ),
    jsonb_build_object(
      'payment_id', v_payment.id,
      'student_id', v_student_id,
      'amount_minor', p_amount_minor,
      'available_credit_minor', v_credit_after,
      'credit_debits', v_credit_debits,
      'recorded_by', v_actor
    )
  );

  return v_refund_id;
end
$function$;

create or replace function public.prevent_reversal_of_refunded_payment()
returns trigger
language plpgsql security definer set search_path=''
as $function$
begin
  if new.reverses_payment_id is not null and (
    exists (
      select 1 from public.payment_refunds r
      where r.payment_id = new.reverses_payment_id
    )
    or exists (
      select 1 from public.payment_refund_credit_allocations d
      where d.credit_payment_id = new.reverses_payment_id
    )
  ) then
    raise exception 'Payment has recorded refunds and cannot be reversed';
  end if;
  return new;
end
$function$;

drop trigger if exists payment_refunds_block_reversal on public.payments;
create trigger payment_refunds_block_reversal
before insert on public.payments
for each row execute function public.prevent_reversal_of_refunded_payment();

create or replace function public.reverse_confirmed_payment(
  p_payment_id uuid,
  p_reason text
) returns uuid
language plpgsql security definer set search_path=''
as $function$
declare
  v_actor uuid := public.require_permission('reverse_payments');
  v_student_id uuid;
  v_payment public.payments%rowtype;
  v_reversal uuid;
  v_alloc record;
begin
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Reversal reason required';
  end if;

  select p.student_id into v_student_id
  from public.payments p where p.id = p_payment_id;
  if v_student_id is null then
    raise exception 'Confirmed payment not found';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_student_id::text, 20261229));

  select * into v_payment
  from public.payments
  where id = p_payment_id
  for update;

  if not found or v_payment.status <> 'confirmed' then
    raise exception 'Confirmed payment not found';
  end if;
  if exists(select 1 from public.payments where reverses_payment_id = p_payment_id) then
    raise exception 'Payment already reversed';
  end if;

  perform 1 from public.students where id = v_payment.student_id for update;

  insert into public.payments(
    student_id, status, amount_minor, payment_method, payment_reference,
    payment_date, notes, reverses_payment_id, recorded_by
  )
  values(
    v_payment.student_id, 'reversal', -v_payment.amount_minor, v_payment.payment_method,
    v_payment.payment_reference, current_date, 'Reversal: ' || trim(p_reason),
    v_payment.id, v_actor
  )
  returning id into v_reversal;

  for v_alloc in
    select a.id, a.obligation_id,
      a.amount_minor + coalesce((
        select sum(ra.amount_minor)
        from public.payment_allocations ra
        where ra.reverses_allocation_id = a.id
      ), 0) as net_amount
    from public.payment_allocations a
    where a.payment_id = p_payment_id
    order by a.created_at, a.id
    for update
  loop
    if v_alloc.net_amount > 0 then
      insert into public.payment_allocations(
        payment_id, obligation_id, amount_minor, reverses_allocation_id
      ) values (
        v_reversal, v_alloc.obligation_id, -v_alloc.net_amount, v_alloc.id
      );
    end if;
  end loop;

  perform public.write_audit(
    'payment_reversed',
    'payment',
    p_payment_id::text,
    trim(p_reason),
    jsonb_build_object('amount_minor', v_payment.amount_minor),
    jsonb_build_object(
      'reversal_payment_id', v_reversal,
      'reversed_amount_minor', v_payment.amount_minor
    )
  );
  perform public.allocate_student_credit_oldest_first_internal(v_payment.student_id);
  return v_reversal;
end
$function$;

create or replace function public.get_student_money_ledger(p_student_id uuid default null)
returns table(student_id uuid, student_number text, balance_minor bigint, ledger jsonb)
language plpgsql security definer set search_path=''
as $function$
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
      'Refund against payment ' || r.payment_id::text || ': ' || r.reason,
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

create or replace function public.student_directory_rows()
returns table (
  student_id uuid, full_name text, email text, student_number text,
  is_active boolean, profile_active boolean, net_paid_minor bigint,
  outstanding_minor bigint, has_obligations boolean, package_fee_minor bigint
)
language plpgsql security definer set search_path=public
as $function$
begin
  if not public.has_permission('view_students') then
    return;
  end if;
  return query
  select s.id, p.full_name, p.email, s.student_number, s.is_active, p.is_active,
    (
      coalesce(pay.net_paid_minor,0)
      - coalesce(refunds.refunded_minor,0)
    )::bigint,
    coalesce(obl.outstanding_minor,0)::bigint,
    coalesce(obl.obligation_count,0) > 0,
    s.package_fee_minor
  from public.students s
  join public.profiles p on p.id = s.profile_id
  left join lateral (
    select sum(pm.amount_minor)::bigint as net_paid_minor
    from public.payments pm
    where pm.student_id = s.id and pm.status::text in ('confirmed','reversal')
  ) pay on true
  left join lateral (
    select sum(r.amount_minor)::bigint as refunded_minor
    from public.payment_refunds r where r.student_id = s.id
  ) refunds on true
  left join lateral (
    select count(*)::bigint as obligation_count,
           sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    where o.student_id = s.id
  ) obl on true;
end
$function$;

create or replace function public.get_student_financial_snapshot(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_result jsonb;
begin
  perform public.require_permission('view_financial_records');
  select jsonb_build_object(
    'student_id',s.id,
    'student_number',s.student_number,
    'package_fee_minor',s.package_fee_minor,
    'confirmed_paid_minor',
      coalesce((select sum(p.amount_minor) from public.payments p where p.student_id=s.id),0)
      - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0),
    'scheduled_instalments_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id and o.obligation_type='instalment'),0),
    'scheduled_obligations_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id),0),
    'outstanding_scheduled_minor',coalesce((select sum(public.obligation_outstanding_minor(o.id)) from public.obligations o where o.student_id=s.id),0),
    'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(p.id)) from public.payments p where p.student_id=s.id and p.status='confirmed'),0)
  ) into v_result
  from public.students s
  where s.id=p_student_id and s.is_active;
  if v_result is null then raise exception 'Active student not found'; end if;
  perform public.write_audit('student_financial_snapshot_viewed','student',p_student_id::text,null,null,null,null,
    jsonb_build_object('access_path','committee_financial_snapshot'));
  return v_result;
end
$function$;

create or replace function public.admin_get_student_financial_snapshot(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_result jsonb;
begin
  perform public.require_super_admin();
  if public.current_impersonated_student_id() is distinct from p_student_id then
    raise exception 'Start impersonation session for this student first';
  end if;
  select jsonb_build_object(
    'student_id',s.id,
    'student_number',s.student_number,
    'package_fee_minor',s.package_fee_minor,
    'confirmed_paid_minor',
      coalesce((select sum(p.amount_minor) from public.payments p where p.student_id=s.id),0)
      - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0),
    'scheduled_instalments_minor',coalesce((select sum(o.amount_minor) from public.obligations o where o.student_id=s.id and o.obligation_type='instalment'),0),
    'outstanding_scheduled_minor',coalesce((select sum(public.obligation_outstanding_minor(o.id)) from public.obligations o where o.student_id=s.id),0),
    'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(p.id)) from public.payments p where p.student_id=s.id and p.status='confirmed'),0)
  ) into v_result
  from public.students s where s.id=p_student_id;
  if v_result is null then raise exception 'Student not found'; end if;
  perform public.write_audit('student_financial_snapshot_viewed','student',p_student_id::text,null,null,null,p_student_id);
  return v_result;
end
$function$;

create or replace function public.admin_get_student_dossier(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $function$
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
    'refunds',coalesce((
      select jsonb_agg(to_jsonb(r) order by r.created_at desc)
      from public.payment_refunds r where r.student_id=s.id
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
  perform public.write_audit('student_dossier_viewed','student',p_student_id::text,null,null,null);
  return v_result;
end
$function$;

create or replace function public.admin_get_impersonated_student_portal_data()
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_student uuid;
  v_result jsonb;
begin
  perform public.require_super_admin();
  v_student := public.current_impersonated_student_id();
  if v_student is null then raise exception 'No active student impersonation session'; end if;
  select jsonb_build_object(
    'student',jsonb_build_object('id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,'full_name',p.full_name,'email',p.email),
    'obligations',coalesce((select jsonb_agg(jsonb_build_object(
      'id',o.id,'description',o.description,'obligation_type',o.obligation_type,'amount_minor',o.amount_minor,'due_at',o.due_at,
      'paid_minor',coalesce((select sum(a.amount_minor) from public.payment_allocations a where a.obligation_id=o.id),0),
      'waived_minor',coalesce((select sum(w.amount_minor) from public.obligation_waivers w where w.obligation_id=o.id),0),
      'remaining_minor',public.obligation_outstanding_minor(o.id)
    ) order by o.due_at,o.created_at) from public.obligations o where o.student_id=s.id),'[]'::jsonb),
    'payments',coalesce((select jsonb_agg(jsonb_build_object(
      'id',pay.id,'status',pay.status,'amount_minor',pay.amount_minor,'payment_method',pay.payment_method,
      'payment_reference',pay.payment_reference,'payment_date',pay.payment_date,'notes',pay.notes,'created_at',pay.created_at
    ) order by pay.payment_date desc,pay.created_at desc) from public.payments pay where pay.student_id=s.id),'[]'::jsonb),
    'refunds',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from public.payment_refunds r where r.student_id=s.id),'[]'::jsonb),
    'proofs',coalesce((select jsonb_agg(jsonb_build_object(
      'id',pr.id,'claimed_amount_minor',pr.claimed_amount_minor,'status',pr.status,'student_note',pr.student_note,
      'reviewer_note',pr.reviewer_note,'submitted_at',pr.submitted_at
    ) order by pr.submitted_at desc) from public.payment_proofs pr where pr.student_id=s.id),'[]'::jsonb),
    'available_credit_minor',coalesce((select sum(public.payment_unallocated_minor(pay.id)) from public.payments pay where pay.student_id=s.id and pay.status='confirmed'),0),
    'confirmed_paid_minor',
      coalesce((select sum(pay.amount_minor) from public.payments pay where pay.student_id=s.id),0)
      - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0)
  ) into v_result
  from public.students s left join public.profiles p on p.id=s.profile_id
  where s.id=v_student and s.is_active;
  if v_result is null then raise exception 'Active student not found'; end if;
  perform public.write_audit('student_portal_viewed_as_admin','student',v_student::text,null,null,null,v_student,
    jsonb_build_object('access_path','scoped_impersonation'));
  return v_result;
end
$function$;

create or replace function public.admin_export_financial_data()
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_actor uuid := public.require_permission('view_reports');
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
        (
          coalesce(sum(pay.amount_minor) filter(where pay.status::text in ('confirmed','reversal')),0)
          - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0)
        )::bigint as net_paid_minor,
        coalesce(sum(public.payment_unallocated_minor(pay.id)) filter(where pay.status='confirmed'),0)::bigint as available_credit_minor
      from public.payments pay where pay.student_id=s.id
    ) pay on true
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
    'refunds',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.payment_refunds r),
    'refund_credit_allocations',(select coalesce(jsonb_agg(to_jsonb(d)),'[]'::jsonb) from public.payment_refund_credit_allocations d),
    'allocations',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.payment_allocations a),
    'waivers',(select coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb) from public.obligation_waivers w),
    'waiver_reinstatements',(select coalesce(jsonb_agg(to_jsonb(r)),'[]'::jsonb) from public.obligation_waiver_reinstatements r),
    'proofs',(select coalesce(jsonb_agg(jsonb_build_object(
      'id',pr.id,'student_id',pr.student_id,'resulting_payment_id',pr.resulting_payment_id,
      'submitted_at',pr.submitted_at,'claimed_amount_minor',pr.claimed_amount_minor,
      'status',pr.status,'reviewer_note',pr.reviewer_note,'reviewed_by',pr.reviewed_by,
      'reviewed_at',pr.reviewed_at,'storage_bucket',pr.storage_bucket,'storage_path',pr.storage_path
    )),'[]'::jsonb) from public.payment_proofs pr),
    'audit_logs',(select coalesce(jsonb_agg(to_jsonb(a)),'[]'::jsonb) from public.audit_logs a)
  ) into v_result;
  return v_result;
end
$function$;

create or replace function public.admin_begin_student_deletion(p_student_id uuid)
returns jsonb
language plpgsql security definer set search_path=''
as $function$
declare
  v_actor uuid := public.require_permission('delete_students');
  v_student public.students%rowtype;
  v_profile public.profiles%rowtype;
  v_proof_files jsonb;
  v_audit_id bigint;
  v_payment_ids uuid[];
  v_obligation_ids uuid[];
begin
  select * into v_student from public.students where id=p_student_id for update;
  if not found then raise exception 'Student not found'; end if;
  select * into v_profile from public.profiles where id=v_student.profile_id for update;
  if not found then raise exception 'Student profile not found'; end if;
  if v_profile.id=v_actor then raise exception 'You cannot delete your own account'; end if;
  if v_profile.role<>'student'::public.app_role then raise exception 'Target is not a student account'; end if;

  select coalesce(array_agg(id),'{}'::uuid[]) into v_obligation_ids
  from public.obligations where student_id=p_student_id;
  select coalesce(array_agg(id),'{}'::uuid[]) into v_payment_ids
  from public.payments where student_id=p_student_id;

  select coalesce(jsonb_agg(jsonb_build_object('bucket',storage_bucket,'path',storage_path)),'[]'::jsonb)
    into v_proof_files
  from public.payment_proofs
  where student_id=p_student_id and storage_bucket is not null and storage_path is not null;

  v_audit_id:=public.write_audit(
    'student_permanently_deleted','student',p_student_id::text,
    'Permanent deletion requested by Super Admin',
    jsonb_build_object('full_name',v_profile.full_name,'email',v_profile.email,
      'student_number',v_student.student_number,'profile_id',v_profile.id),
    jsonb_build_object('database_rows_deleted',true,'external_cleanup','pending'),
    null,
    jsonb_build_object('deletion_job',true,'external_cleanup',
      jsonb_build_object('status','pending','storage_remaining',v_proof_files,
        'auth_user_id',v_profile.id,'auth_pending',true,'last_error',null))
  );

  delete from public.payment_allocations
  where payment_id=any(v_payment_ids) or obligation_id=any(v_obligation_ids);

  update public.payment_proofs set resulting_payment_id=null
  where student_id=p_student_id and resulting_payment_id=any(v_payment_ids);

  -- Refund rows are removed as part of this permanent deletion; their audit_logs remain.
  delete from public.payment_refunds where student_id=p_student_id;

  delete from public.payments where student_id=p_student_id;

  delete from public.obligation_waiver_reinstatements
  where waiver_id in (
    select id from public.obligation_waivers where obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers where obligation_id=any(v_obligation_ids);

  delete from public.payment_proofs where student_id=p_student_id;
  delete from public.impersonation_sessions where student_id=p_student_id;
  delete from public.obligations where student_id=p_student_id;

  update public.students set profile_id=null where id=p_student_id;
  delete from public.profiles where id=v_profile.id;
  delete from public.students where id=p_student_id;

  return jsonb_build_object('success',true,'audit_id',v_audit_id,
    'student_name',v_profile.full_name,'storage_remaining',v_proof_files,
    'auth_user_id',v_profile.id,'auth_pending',true);
end
$function$;
