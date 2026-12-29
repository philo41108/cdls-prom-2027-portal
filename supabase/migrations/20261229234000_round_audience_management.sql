-- Round audience is part of the existing deposit-round model.
-- Existing rounds remain "all"; selected membership is stored explicitly.
begin;

alter table public.deposit_rounds
  add column if not exists audience_mode text not null default 'all';

alter table public.deposit_rounds
  drop constraint if exists deposit_rounds_audience_mode_check;
alter table public.deposit_rounds
  add constraint deposit_rounds_audience_mode_check
  check (audience_mode in ('all','selected'));

create table if not exists public.deposit_round_audience_members (
  round_id uuid not null references public.deposit_rounds(id) on delete cascade,
  student_id uuid not null references public.students(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (round_id,student_id)
);
create index if not exists deposit_round_audience_members_student_idx
  on public.deposit_round_audience_members(student_id,round_id);
alter table public.deposit_round_audience_members enable row level security;

-- Keep the explicit audience list synchronized if an instalment is removed
-- through the student's profile's unified obligation-removal control.
create or replace function private.remove_round_audience_member_on_obligation_delete()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if old.obligation_type='instalment' and old.deposit_round_id is not null then
    delete from public.deposit_round_audience_members
    where round_id=old.deposit_round_id and student_id=old.student_id;
  end if;
  return old;
end
$function$;

drop trigger if exists sync_round_audience_on_obligation_delete on public.obligations;
create trigger sync_round_audience_on_obligation_delete
before delete on public.obligations
for each row execute function private.remove_round_audience_member_on_obligation_delete();

-- One creation engine supports both the default all-student audience and a
-- selected audience. The old seven-argument entry point is removed so the
-- client has one unambiguous round-creation path.
create or replace function public.create_deposit_round(
  p_name text,
  p_amount_minor bigint,
  p_due_at date,
  p_late_fee_minor bigint default 0,
  p_description text default null,
  p_sequence_no integer default null,
  p_allow_over_package_fee boolean default false,
  p_audience_mode text default 'all',
  p_student_ids uuid[] default null,
  p_reason text default null
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid:=public.require_permission('create_deposit_rounds');
  v_round uuid;
  v_seq integer;
  v_student_id uuid;
  v_student_ids uuid[];
  v_scheduled bigint;
  v_package_fee bigint;
begin
  if p_name is null or length(trim(p_name))=0
     or p_amount_minor is null or p_amount_minor<=0
     or p_due_at is null or coalesce(p_late_fee_minor,0)<0
     or coalesce(trim(p_reason),'')='' then
    raise exception 'Invalid deposit round details or missing reason';
  end if;
  if coalesce(p_audience_mode,'') not in ('all','selected') then
    raise exception 'Audience must be all or selected';
  end if;
  if p_audience_mode='selected' then
    if coalesce(cardinality(p_student_ids),0)=0
       or array_position(p_student_ids,null::uuid) is not null
       or cardinality(p_student_ids)<>(select count(distinct x) from unnest(p_student_ids) x) then
      raise exception 'Select at least one unique student for this round';
    end if;
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_student_ids
    from public.students s
    where s.is_active and s.id=any(p_student_ids);
    if cardinality(v_student_ids)<>cardinality(p_student_ids) then
      raise exception 'Every selected student must exist and be active';
    end if;
  else
    select coalesce(array_agg(s.id order by s.id),'{}'::uuid[])
      into v_student_ids
    from public.students s
    where s.is_active;
  end if;
  if cardinality(v_student_ids)=0 then
    raise exception 'There are no active students in this audience';
  end if;

  if p_allow_over_package_fee
     and public.current_app_role() is distinct from 'super_admin'::public.app_role then
    raise exception 'Only Super Admin can override package fee limit' using errcode='42501';
  end if;

  perform pg_advisory_xact_lock(hashtext('cdls_deposit_schedule'));
  perform pg_advisory_xact_lock(hashtextextended(x::text,20261229))
  from unnest(v_student_ids) x order by x;
  perform 1 from public.students s
  where s.id=any(v_student_ids)
  order by s.id for update;

  select coalesce(max(sequence_no),0)+1 into v_seq
  from public.deposit_rounds;
  if p_sequence_no is not null then v_seq:=p_sequence_no; end if;
  if exists(select 1 from public.deposit_rounds where sequence_no=v_seq) then
    raise exception 'Sequence number already in use';
  end if;

  if not p_allow_over_package_fee then
    for v_student_id in select unnest(v_student_ids) order by 1 loop
      select s.package_fee_minor,
             coalesce((select sum(o.amount_minor)
                       from public.obligations o
                       where o.student_id=s.id and o.obligation_type='instalment'),0)
        into v_package_fee,v_scheduled
      from public.students s where s.id=v_student_id;
      if v_scheduled+p_amount_minor>v_package_fee then
        raise exception 'Round exceeds package fee for student %',v_student_id;
      end if;
    end loop;
  end if;

  insert into public.deposit_rounds(
    name,description,amount_minor,due_at,late_fee_minor,sequence_no,created_by,audience_mode
  ) values(
    trim(p_name),nullif(trim(p_description),''),p_amount_minor,p_due_at,
    coalesce(p_late_fee_minor,0),v_seq,v_actor,p_audience_mode
  ) returning id into v_round;

  if p_audience_mode='selected' then
    insert into public.deposit_round_audience_members(round_id,student_id)
    select v_round,x from unnest(v_student_ids) x;
  end if;

  for v_student_id in select unnest(v_student_ids) order by 1 loop
    insert into public.obligations(
      student_id,deposit_round_id,obligation_type,description,amount_minor,due_at,created_by
    ) values(
      v_student_id,v_round,'instalment',trim(p_name),p_amount_minor,p_due_at,v_actor
    );
    perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  perform public.write_audit(
    'deposit_round_created','deposit_round',v_round::text,trim(p_reason),null,
    jsonb_build_object(
      'name',trim(p_name),'description',nullif(trim(p_description),''),
      'amount_minor',p_amount_minor,'due_at',p_due_at,
      'late_fee_minor',coalesce(p_late_fee_minor,0),'sequence_no',v_seq,
      'audience_mode',p_audience_mode,'student_ids',to_jsonb(v_student_ids)
    )
  );
  return v_round;
end
$function$;

-- Identify the ten-argument function just created above by its declared
-- argument names and count. Derive its identity signature from pg_proc, then
-- remove every other overload without comparing separately-built type arrays.
do $migration$
declare
  v_keep_oid oid;
  v_keep_count integer;
  v_keep_signature text;
  v_signature text;
  v_remaining text;
  v_remaining_count integer;
begin
  select count(*)::integer
    into v_keep_count
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname='create_deposit_round'
    and p.prokind='f'
    and p.pronargs=10
    and p.proargnames=array[
      'p_name','p_amount_minor','p_due_at','p_late_fee_minor',
      'p_description','p_sequence_no','p_allow_over_package_fee',
      'p_audience_mode','p_student_ids','p_reason'
    ]::text[];

  if v_keep_count <> 1 then
    select coalesce(string_agg(
      format('(%s)',pg_get_function_identity_arguments(p.oid)),
      '; ' order by p.pronargs,pg_get_function_identity_arguments(p.oid)
    ),'<none>')
      into v_remaining
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public'
      and p.proname='create_deposit_round'
      and p.prokind='f';

    raise exception
      'Expected one newly-created ten-argument create_deposit_round identified by argument names; found %. Remaining overloads: %',
      v_keep_count,v_remaining;
  end if;

  select p.oid,pg_get_function_identity_arguments(p.oid)
    into v_keep_oid,v_keep_signature
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname='create_deposit_round'
    and p.prokind='f'
    and p.pronargs=10
    and p.proargnames=array[
      'p_name','p_amount_minor','p_due_at','p_late_fee_minor',
      'p_description','p_sequence_no','p_allow_over_package_fee',
      'p_audience_mode','p_student_ids','p_reason'
    ]::text[];

  for v_signature in
    select pg_get_function_identity_arguments(p.oid)
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public'
      and p.proname='create_deposit_round'
      and p.prokind='f'
      and pg_get_function_identity_arguments(p.oid)<>v_keep_signature
  loop
    execute format('drop function public.create_deposit_round(%s)',v_signature);
  end loop;

  select count(*)::integer,
         coalesce(string_agg(
           format('(%s)',pg_get_function_identity_arguments(p.oid)),
           '; ' order by p.pronargs,pg_get_function_identity_arguments(p.oid)
         ),'<none>')
    into v_remaining_count,v_remaining
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public'
    and p.proname='create_deposit_round'
    and p.prokind='f';

  if v_remaining_count <> 1
     or not exists (
       select 1 from pg_catalog.pg_proc p
       where p.oid=v_keep_oid
         and p.pronargs=10
     ) then
    raise exception
      'Expected exactly the new ten-argument public.create_deposit_round after overload cleanup; found %. Remaining overloads: %',
      v_remaining_count,v_remaining;
  end if;
end
$migration$;

create or replace function public.admin_update_deposit_round_audience(
  p_round_id uuid,
  p_audience_mode text,
  p_student_ids uuid[],
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid:=public.require_super_admin();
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

  update public.deposit_rounds
  set audience_mode=p_audience_mode,updated_at=now()
  where id=p_round_id;

  delete from public.deposit_round_audience_members where round_id=p_round_id;
  if p_audience_mode='selected' then
    insert into public.deposit_round_audience_members(round_id,student_id)
    select p_round_id,x from unnest(v_desired_ids) x;
  end if;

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

create or replace function public.admin_get_deposit_round_audience(p_round_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid:=public.require_super_admin();
  v_round public.deposit_rounds%rowtype;
  v_member_ids uuid[];
begin
  select * into v_round from public.deposit_rounds where id=p_round_id;
  if not found then raise exception 'Deposit round not found'; end if;
  select coalesce(array_agg(o.student_id order by o.student_id),'{}'::uuid[])
    into v_member_ids
  from public.obligations o
  where o.deposit_round_id=p_round_id and o.obligation_type='instalment';
  return jsonb_build_object(
    'round_id',p_round_id,
    'audience_mode',v_round.audience_mode,
    'student_ids',to_jsonb(v_member_ids)
  );
end
$function$;

revoke all on function public.create_deposit_round(text,bigint,date,bigint,text,integer,boolean,text,uuid[],text) from public,anon;
grant execute on function public.create_deposit_round(text,bigint,date,bigint,text,integer,boolean,text,uuid[],text) to authenticated;
revoke all on function public.admin_get_deposit_round_audience(uuid) from public,anon;
grant execute on function public.admin_get_deposit_round_audience(uuid) to authenticated;
revoke all on function public.admin_update_deposit_round_audience(uuid,text,uuid[],text) from public,anon;
grant execute on function public.admin_update_deposit_round_audience(uuid,text,uuid[],text) to authenticated;

commit;
