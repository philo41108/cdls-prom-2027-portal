-- Item 7: a late fee and its waiver are never deleted again.
--
-- Before: private.reconcile_student_late_fees deleted the fee's allocation rows,
-- its waiver reinstatements, its waivers and then the obligation itself whenever
-- the parent instalment stopped being overdue. Every Statement, export and
-- dossier changed retroactively, a granted waiver was destroyed, and a fee that
-- came back later came back at full price with no history.
--
-- After:
--   * the fee row is kept for good;
--   * money allocated to it is released with reversing allocation rows, so the
--     payment stays and the money returns to the student's credit;
--   * whatever is still outstanding is offset with an automatic waiver, which
--     leaves the fee visibly owed and visibly suspended instead of gone;
--   * when the parent is overdue again, the automatic offset is lifted with a
--     reinstatement row (the existing mechanism the committee's Reinstate button
--     already uses), so the same fee is owed again, not a new one;
--   * the fee is stamped with the deadline it belongs to: due_at = the parent's
--     due date, assessed_at = the Cairo midnight after that date, instead of the
--     moment somebody happened to read a ledger.
--
-- The eligibility test keeps the live, reversal-aware form: a reversal
-- allocation nets against the allocation it reverses, so a reversed on-time
-- payment stops suppressing the fee.
--
-- Callers of this function keep working unchanged: record_confirmed_payment,
-- approve_payment_proof, reverse_confirmed_payment,
-- admin_update_student_obligation_due_date, admin_remove_student_obligation,
-- admin_delete_deposit_round and get_student_money_ledger all call it for its
-- side effect and ignore its void return, and all of them still get the fee
-- created, kept or reinstated in the same transaction. The one visible change
-- for them is that a ledger read can no longer delete a fee.
--
-- Data impact on existing rows: no backfill. Fees and waivers already deleted by
-- the old code are gone and stay gone; nothing is repriced. From now on, a fee
-- that stops being due is suspended (waiver + reversal allocations) rather than
-- removed, so students and the Statement will show a suspended fee line and its
-- offset where they used to show nothing.

create or replace function private.reconcile_student_late_fees(p_student_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_parent record;
  v_fee record;
  v_w record;
  v_rel record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid := auth.uid();
  v_credit_released boolean := false;
  v_outstanding bigint;
  v_remaining bigint;
  v_offset_reason constant text := 'Automatic: instalment no longer overdue';
  v_reinstate_reason constant text := 'Automatic: instalment overdue again';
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

    if v_overdue and not exists (
      select 1
      from public.audit_logs al
      where al.action_key='obligation_removed'
        and coalesce(al.metadata->'removed_late_fee_parent_ids','[]'::jsonb) ? v_parent.id::text
    ) then
      select o.id into v_fee from public.obligations o
      where o.student_id=p_student_id and o.obligation_type='late_fee'
        and o.parent_obligation_id=v_parent.id
      order by o.created_at,o.id limit 1 for update;

      if v_fee.id is null then
        insert into public.obligations(
          student_id,deposit_round_id,obligation_type,parent_obligation_id,
          description,amount_minor,due_at,assessed_at,created_by
        ) values(
          p_student_id,v_parent.deposit_round_id,'late_fee',v_parent.id,
          'Late fee: '||v_parent.description,v_fee_minor,v_parent.due_at,
          (v_parent.due_at + 1)::timestamp at time zone 'Africa/Cairo',
          v_actor
        ) returning id into v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_assessed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
            'amount_minor',v_fee_minor,'due_at',v_parent.due_at)
        );
      else
        for v_w in
          select w.id, w.amount_minor,
                 coalesce((select sum(r.amount_minor) from public.obligation_waiver_reinstatements r
                           where r.waiver_id=w.id),0) as reinstated_minor
          from public.obligation_waivers w
          where w.obligation_id=v_fee.id and w.reason=v_offset_reason
          order by w.created_at,w.id
          for update
        loop
          v_remaining := v_w.amount_minor - v_w.reinstated_minor;
          if v_remaining > 0 then
            insert into public.obligation_waiver_reinstatements(waiver_id,amount_minor,reason,created_by)
            values(v_w.id,v_remaining,v_reinstate_reason,v_actor);

            v_credit_released := true;

            perform public.write_audit(
              'automatic_late_fee_reinstated','obligation',v_fee.id::text,null,null,
              jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
                'amount_minor',v_remaining)
            );
          end if;
        end loop;
      end if;
    else
      for v_fee in
        select o.id from public.obligations o
        where o.student_id=p_student_id and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.id for update
      loop
        for v_rel in
          select a.id, a.payment_id, a.obligation_id,
                 a.amount_minor+coalesce((select sum(ra.amount_minor)
                   from public.payment_allocations ra
                   where ra.reverses_allocation_id=a.id),0) as net_amount
          from public.payment_allocations a
          where a.obligation_id=v_fee.id
            and a.reverses_allocation_id is null
          order by a.created_at,a.id
          for update
        loop
          if v_rel.net_amount > 0 then
            insert into public.payment_allocations(
              payment_id,obligation_id,amount_minor,reverses_allocation_id
            ) values(
              v_rel.payment_id,v_rel.obligation_id,-v_rel.net_amount,v_rel.id
            );
            v_credit_released := true;
          end if;
        end loop;

        v_outstanding := public.obligation_outstanding_minor(v_fee.id);
        if v_outstanding > 0 then
          insert into public.obligation_waivers(obligation_id,amount_minor,reason,created_by)
          values(v_fee.id,v_outstanding,v_offset_reason,v_actor);

          perform public.write_audit(
            'automatic_late_fee_suspended','obligation',v_fee.id::text,null,null,
            jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,
              'amount_minor',v_outstanding)
          );
        end if;
      end loop;
    end if;
  end loop;

  if v_credit_released then
    perform public.allocate_student_credit_oldest_first_internal(p_student_id);
  end if;
end
$function$;

revoke all on function private.reconcile_student_late_fees(uuid) from public, anon, authenticated;
