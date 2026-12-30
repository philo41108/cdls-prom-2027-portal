-- 20261230150500_bill_only_rounds_the_student_is_in.sql
--
-- Defect: creating an account billed the student for every deposit round on the
-- schedule, including rounds whose audience is a selected list the student is
-- not on. The billing insert happens in the admin-create-account edge function,
-- which reads deposit_rounds and inserts one instalment obligation per round
-- without looking at audience_mode or deposit_round_audience_members.
--
-- This migration makes the database enforce the rule instead of the caller, so
-- every path that bills a round - the edge function, create_deposit_round,
-- admin_update_deposit_round_audience, or anything written later - bills only
-- rounds where the audience is everyone ('all') or the student is on the
-- round's audience list ('selected' + a deposit_round_audience_members row).
--
-- A skipped row is recorded in the audit log as
-- round_obligation_skipped_outside_audience so the skip is visible rather than
-- silent.
--
-- admin_update_deposit_round_audience is reordered to write the round's audience
-- list before it bills the students it is adding. Without that reorder the new
-- guard would skip the very students the editor was adding, because the
-- membership rows were written after the obligations.
--
-- Existing data: nothing is rewritten and no existing obligation is deleted.
-- Rounds created before this migration keep exactly the obligations they have.

create or replace function public.round_is_billable_to_student(p_round_id uuid, p_student_id uuid)
returns boolean
language sql
stable security definer
set search_path=''
as $function$
  select exists(
    select 1
    from public.deposit_rounds r
    where r.id=p_round_id
      and (
        r.audience_mode='all'
        or exists(
          select 1 from public.deposit_round_audience_members m
          where m.round_id=r.id and m.student_id=p_student_id
        )
      )
  )
$function$;

revoke all on function public.round_is_billable_to_student(uuid,uuid) from public, anon, authenticated;

create or replace function public.enforce_round_audience_on_obligation_insert()
returns trigger
language plpgsql
security definer
set search_path=''
as $function$
begin
  if new.obligation_type='instalment' and new.deposit_round_id is not null then
    if not public.round_is_billable_to_student(new.deposit_round_id,new.student_id) then
      perform public.write_audit(
        'round_obligation_skipped_outside_audience','deposit_round',new.deposit_round_id::text,
        'Student is not in this round''s audience, so the round was not billed to them',
        null,null,null,
        jsonb_build_object(
          'student_id',new.student_id,
          'amount_minor',new.amount_minor,
          'description',new.description,
          'due_at',new.due_at
        )
      );
      return null;
    end if;
  end if;
  return new;
end
$function$;

drop trigger if exists obligations_enforce_round_audience on public.obligations;
create trigger obligations_enforce_round_audience
  before insert on public.obligations
  for each row execute function public.enforce_round_audience_on_obligation_insert();

create or replace function public.admin_update_deposit_round_audience(p_round_id uuid, p_audience_mode text, p_student_ids uuid[], p_reason text)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_actor uuid:=public.require_permission('edit_round_audience');
  v_round public.deposit_rounds%rowtype;
  v_current_ids uuid[];
  v_desired_ids uuid[];
  v_added_ids uuid[];
  v_removed_ids uuid[];
  v_student_id uuid;
  v_obligation_id uuid;
  v_remove_result jsonb;
  v_scheduled bigint;
  v_paid_before bigint;
  v_paid_after bigint;
  v_affected_ids uuid[];
  v_removed_count integer:=0;
  v_released_minor bigint:=0;
  v_reallocated_minor bigint:=0;
  v_before jsonb;
  v_after jsonb;
begin
  if p_round_id is null then raise exception 'Round id is required'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  if coalesce(p_audience_mode,'') not in ('all','selected') then
    raise exception 'Audience must be all or selected';
  end if;

  perform pg_advisory_xact_lock(hashtext('cdls_deposit_schedule'));
  select * into v_round from public.deposit_rounds
  where id=p_round_id for update;
  if not found then raise exception 'Deposit round not found'; end if;

  if v_round.audience_mode='selected' then
    select coalesce(array_agg(m.student_id order by m.student_id),'{}'::uuid[])
      into v_current_ids
    from public.deposit_round_audience_members m
    where m.round_id=p_round_id;
  else
    select coalesce(array_agg(o.student_id order by o.student_id),'{}'::uuid[])
      into v_current_ids
    from public.obligations o
    where o.deposit_round_id=p_round_id and o.obligation_type='instalment';
  end if;

  if p_audience_mode='selected' then
    if coalesce(cardinality(p_student_ids),0)=0
       or array_position(p_student_ids,null::uuid) is not null
       or cardinality(p_student_ids)<>(select count(distinct x) from unnest(p_student_ids) x) then
      raise exception 'Select at least one unique student for this round';
    end if;
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_desired_ids
    from public.students s
    where s.id=any(p_student_ids)
      and (s.is_active or s.id=any(v_current_ids));
    if cardinality(v_desired_ids)<>cardinality(p_student_ids) then
      raise exception 'Selected students must be active, unless they are already members being retained';
    end if;
  elsif v_round.audience_mode='all' then
    -- Saving an existing all-student round preserves its historical membership
    -- snapshot. To add/remove individuals, switch it to Selected explicitly.
    v_desired_ids:=v_current_ids;
  else
    -- Switching a selected round back to Everyone includes all active students.
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_desired_ids
    from public.students s where s.is_active;
  end if;
  if cardinality(v_desired_ids)=0 then
    raise exception 'The round audience cannot be empty';
  end if;

  v_added_ids:=array(select x from unnest(v_desired_ids) x where not x=any(v_current_ids) order by x);
  v_removed_ids:=array(select x from unnest(v_current_ids) x where not x=any(v_desired_ids) order by x);
  if exists(
    select 1 from public.students s
    where s.id=any(v_added_ids) and not s.is_active
  ) then
    raise exception 'Only active students can be added to a round';
  end if;

  v_affected_ids:=array(select distinct x from unnest(v_current_ids||v_desired_ids) x order by x);
  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_affected_ids) x order by x;
  perform 1 from public.students s
  where s.id=any(v_affected_ids)
  order by s.id for update;
  select coalesce(sum(p.amount_minor),0)::bigint into v_paid_before
  from public.payments p
  where p.student_id=any(v_affected_ids) and p.status::text in ('confirmed','reversal');

  v_before:=jsonb_build_object(
    'round',to_jsonb(v_round),'audience_mode',v_round.audience_mode,
    'student_ids',to_jsonb(v_current_ids)
  );

  -- Validate package limits only for newly added students.
  for v_student_id in select unnest(v_added_ids) order by 1 loop
    select coalesce(sum(o.amount_minor),0) into v_scheduled
    from public.obligations o
    where o.student_id=v_student_id and o.obligation_type='instalment';
    if v_scheduled+v_round.amount_minor>(
      select s.package_fee_minor from public.students s where s.id=v_student_id
    ) then
      raise exception 'Round exceeds package fee for student %',v_student_id;
    end if;
  end loop;

  -- Audience first: the round's membership must be true before anything is
  -- billed against it, so the audience guard on obligations lets the added
  -- students through and keeps everybody else out.
  update public.deposit_rounds
  set audience_mode=p_audience_mode,updated_at=now()
  where id=p_round_id;

  delete from public.deposit_round_audience_members where round_id=p_round_id;
  if p_audience_mode='selected' then
    insert into public.deposit_round_audience_members(round_id,student_id)
    select p_round_id,x from unnest(v_desired_ids) x;
  end if;

  -- Remove first, through the unified obligation-removal path. This releases
  -- allocations (including for fully paid instalments) while preserving payments.
  foreach v_student_id in array v_removed_ids loop
    select o.id into v_obligation_id
    from public.obligations o
    where o.deposit_round_id=p_round_id
      and o.student_id=v_student_id
      and o.obligation_type='instalment'
    for update;
    if v_obligation_id is not null then
      v_remove_result:=public.admin_remove_student_obligation(v_obligation_id,p_reason);
      v_removed_count:=v_removed_count+coalesce((v_remove_result->>'removed_obligation_count')::integer,1);
      v_released_minor:=v_released_minor+coalesce((v_remove_result->>'released_allocation_net_minor')::bigint,0);
      v_reallocated_minor:=v_reallocated_minor+coalesce((v_remove_result->>'reallocated_to_other_obligations_minor')::bigint,0);
    end if;
  end loop;

  -- Add new audience members as obligations on this same round.
  foreach v_student_id in array v_added_ids loop
    insert into public.obligations(
      student_id,deposit_round_id,obligation_type,description,amount_minor,due_at,created_by
    ) values(
      v_student_id,p_round_id,'instalment',v_round.name,
      v_round.amount_minor,v_round.due_at,v_actor
    );
    v_reallocated_minor:=v_reallocated_minor+
      public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  select coalesce(sum(p.amount_minor),0)::bigint into v_paid_after
  from public.payments p
  where p.student_id=any(v_affected_ids)
    and p.status::text in ('confirmed','reversal');

  if v_paid_after is distinct from v_paid_before then
    raise exception 'Round audience update unexpectedly changed paid totals';
  end if;

  v_after:=jsonb_build_object(
    'audience_mode',p_audience_mode,'student_ids',to_jsonb(v_desired_ids),
    'added_student_ids',to_jsonb(v_added_ids),
    'removed_student_ids',to_jsonb(v_removed_ids),
    'removed_obligation_count',v_removed_count,
    'released_allocation_minor',v_released_minor,
    'reallocated_minor',v_reallocated_minor,
    'net_paid_total_before_minor',v_paid_before,
    'net_paid_total_after_minor',v_paid_after
  );

  perform public.write_audit(
    'deposit_round_audience_updated','deposit_round',p_round_id::text,
    trim(p_reason),v_before,v_after
  );

  return jsonb_build_object(
    'success',true,'round_id',p_round_id,'audience_mode',p_audience_mode,
    'student_count',cardinality(v_desired_ids),
    'added_count',cardinality(v_added_ids),'removed_count',cardinality(v_removed_ids),
    'removed_obligation_count',v_removed_count,
    'released_allocation_minor',v_released_minor,
    'reallocated_minor',v_reallocated_minor,
    'net_paid_total_before_minor',v_paid_before,
    'net_paid_total_after_minor',v_paid_after
  );
end
$function$;
