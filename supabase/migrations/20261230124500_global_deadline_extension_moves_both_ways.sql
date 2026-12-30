-- Item 1: the global deadline extension must move in both directions.
--
-- Before: set_global_deadline_extension used greatest(due_at, p_new_deadline)
-- and "o.due_at < p_new_deadline". Both are monotonic: a later extension moves
-- deadlines forward, and setting the date back to an earlier value changed
-- nothing, so the grace date moved back while every instalment stayed on the
-- extended date and no fee could return.
--
-- After: a round is moved when it was previously pinned to the old grace date
-- (due_at <= previous grace date), or, on the first extension, when its
-- deadline is earlier than the new one. That keeps rounds that were always
-- later than the extension untouched, and lets a backward move pull the
-- previously extended rounds back to the new date. Instalments follow their
-- round in both directions. A backward move then re-runs late-fee
-- reconciliation for the students in the moved rounds, so fees come back as
-- the deadline passes again.
--
-- Data impact on existing rows: only due dates of rounds that were pinned to
-- the previous grace date (and their instalments) change, plus whatever the
-- reconciliation does. On a backward move reconciliation can create fees for
-- students who are now late again, and, until the never-delete fix lands, it
-- can remove a fee whose parent is no longer overdue. No payment, allocation,
-- waiver or fee row is touched by the deadline move itself.

create or replace function public.set_global_deadline_extension(p_new_deadline date, p_reason text)
returns integer
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.require_super_admin();
  v_old jsonb;
  v_prev date;
  v_count integer := 0;
  v_round record;
  v_round_ids uuid[] := '{}'::uuid[];
  v_student uuid;
begin
  if p_new_deadline is null or coalesce(trim(p_reason),'') = '' then
    raise exception 'A new deadline and reason are required';
  end if;

  select setting_value into v_old
  from public.settings
  where setting_key = 'global_deadline_extension_date'
  for update;

  v_prev := nullif(v_old #>> '{}', 'null')::date;

  for v_round in
    select id, due_at
    from public.deposit_rounds
    where is_active
    order by sequence_no
  loop
    if (v_prev is not null and v_round.due_at <= v_prev)
       or (v_prev is null and v_round.due_at < p_new_deadline) then
      update public.deposit_rounds
      set due_at = p_new_deadline, updated_at = now()
      where id = v_round.id;

      update public.obligations
      set due_at = p_new_deadline
      where deposit_round_id = v_round.id
        and obligation_type = 'instalment'
        and due_at is distinct from p_new_deadline;

      v_round_ids := v_round_ids || v_round.id;
      v_count := v_count + 1;
    end if;
  end loop;

  insert into public.settings(setting_key, setting_value, description, updated_by, updated_at)
  values ('global_deadline_extension_date', to_jsonb(p_new_deadline::text),
    'Global grace-through date. Late fees are not assessed through this date.', v_actor, now())
  on conflict (setting_key) do update
    set setting_value = excluded.setting_value,
        updated_by = excluded.updated_by,
        updated_at = now();

  perform public.write_audit(
    'global_deadline_extended', 'payment_schedule', p_new_deadline::text,
    trim(p_reason), coalesce(v_old, 'null'::jsonb), to_jsonb(p_new_deadline::text),
    null,
    jsonb_build_object(
      'rounds_updated', v_count,
      'previous_grace_date', v_prev,
      'moved_backward', (v_prev is not null and p_new_deadline < v_prev)
    )
  );

  -- Only a backward move needs reconciliation here: it is the case where fees
  -- have to come back. A forward move must not touch fees that already exist.
  if v_prev is not null and p_new_deadline < v_prev and cardinality(v_round_ids) > 0 then
    for v_student in
      select distinct o.student_id
      from public.obligations o
      where o.deposit_round_id = any(v_round_ids)
      order by 1
    loop
      perform private.reconcile_student_late_fees(v_student);
      perform public.allocate_student_credit_oldest_first_internal(v_student);
    end loop;
  end if;

  return v_count;
end
$function$;

revoke all on function public.set_global_deadline_extension(date, text) from public, anon;
grant execute on function public.set_global_deadline_extension(date, text) to authenticated;
