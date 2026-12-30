-- Removing an obligation deleted it but never re-ran the late-fee
-- reconciliation, so a student's fee state could be left stale: a removed fee
-- stayed removed while its instalment was still overdue, and a removal that
-- changed what was overdue left the fee where it was. This adds the
-- reconciliation (and the credit reallocation that follows it) after the removal.
--
-- The body below is the live definition of public.admin_remove_student_obligation
-- captured with pg_get_functiondef() on 2026-12-30; the repository copy in
-- 20261229235900_permissions_panel_capability_expansion.sql is byte-identical
-- apart from this insertion.

begin;

CREATE OR REPLACE FUNCTION public.admin_remove_student_obligation(
  p_obligation_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('remove_student_obligations');
  v_student_id uuid;
  v_target public.obligations%rowtype;
  v_delete_order uuid[];
  v_obligation_ids uuid[];
  v_obligations_before jsonb;
  v_allocations_before jsonb;
  v_waivers_before jsonb;
  v_before jsonb;
  v_late_fee_parent_ids jsonb;
  v_allocation_rows integer:=0;
  v_allocation_net bigint:=0;
  v_paid_total_before bigint:=0;
  v_paid_total_after bigint:=0;
  v_reallocated bigint:=0;
  v_available_credit bigint:=0;
  v_id uuid;
begin
  if p_obligation_id is null then
    raise exception 'Obligation id is required';
  end if;
  if coalesce(trim(p_reason),'')='' then
    raise exception 'A removal reason is required';
  end if;

  select o.student_id into v_student_id
  from public.obligations o
  where o.id=p_obligation_id;
  if not found then
    raise exception 'Obligation not found';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_student_id::text,20261229));
  perform 1 from public.students s where s.id=v_student_id for update;

  select * into v_target
  from public.obligations o
  where o.id=p_obligation_id
  for update;
  if not found then
    raise exception 'Obligation not found';
  end if;

  -- Collect the selected obligation and every dependent descendant. The path
  -- guard protects the traversal even if malformed parent links exist.
  with recursive descendants(id,depth,path) as (
    select o.id,0,array[o.id]::uuid[]
    from public.obligations o
    where o.id=p_obligation_id
    union all
    select child.id,d.depth+1,d.path||child.id
    from public.obligations child
    join descendants d on child.parent_obligation_id=d.id
    where not child.id=any(d.path)
  )
  select array_agg(id order by depth desc,id)
    into v_delete_order
  from descendants;

  if coalesce(cardinality(v_delete_order),0)=0 then
    raise exception 'Obligation not found';
  end if;
  v_obligation_ids:=v_delete_order;

  perform 1 from public.obligations o
  where o.id=any(v_obligation_ids)
  order by o.id
  for update;

  select coalesce(jsonb_agg(to_jsonb(o) order by o.created_at,o.id),'[]'::jsonb)
    into v_obligations_before
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select count(*)::integer,coalesce(sum(a.amount_minor),0)::bigint
    into v_allocation_rows,v_allocation_net
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at,a.id),'[]'::jsonb)
    into v_allocations_before
  from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'waiver',to_jsonb(w),
      'reinstatements',coalesce((
        select jsonb_agg(to_jsonb(r) order by r.created_at,r.id)
        from public.obligation_waiver_reinstatements r
        where r.waiver_id=w.id
      ),'[]'::jsonb)
    ) order by w.created_at,w.id
  ),'[]'::jsonb)
    into v_waivers_before
  from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  select coalesce(jsonb_agg(o.parent_obligation_id::text order by o.id)
    filter(where o.obligation_type='late_fee' and o.parent_obligation_id is not null),'[]'::jsonb)
    into v_late_fee_parent_ids
  from public.obligations o
  where o.id=any(v_obligation_ids);

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_before
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  v_before:=jsonb_build_object(
    'student_id',v_student_id,
    'target_obligation_id',p_obligation_id,
    'target_obligation_type',v_target.obligation_type,
    'obligations',v_obligations_before,
    'allocations',v_allocations_before,
    'waivers_and_reinstatements',v_waivers_before,
    'allocation_rows',v_allocation_rows,
    'allocation_net_minor',v_allocation_net,
    'net_paid_total_minor',v_paid_total_before
  );

  -- Reversal allocation rows reference their original allocation rows with
  -- ON DELETE RESTRICT, so remove those children before the base allocations.
  delete from public.payment_allocations r
  where r.reverses_allocation_id in (
    select base.id
    from public.payment_allocations base
    where base.obligation_id=any(v_obligation_ids)
  );
  delete from public.payment_allocations a
  where a.obligation_id=any(v_obligation_ids);

  delete from public.obligation_waiver_reinstatements r
  where r.waiver_id in (
    select w.id from public.obligation_waivers w
    where w.obligation_id=any(v_obligation_ids)
  );
  delete from public.obligation_waivers w
  where w.obligation_id=any(v_obligation_ids);

  -- The recursive list is deepest-first, satisfying the self-referencing FK.
  foreach v_id in array v_delete_order loop
    delete from public.obligations where id=v_id;
  end loop;

  -- Re-evaluate the student's late fees after the removal, then land any freed
  -- credit on whatever the reconciliation restored.
  perform private.reconcile_student_late_fees(v_student_id);

  -- Do not leave released money idle when other obligations remain due.
  v_reallocated:=public.allocate_student_credit_oldest_first_internal(v_student_id);

  select coalesce(sum(public.payment_unallocated_minor(p.id)),0)::bigint
    into v_available_credit
  from public.payments p
  where p.student_id=v_student_id and p.status='confirmed';

  select coalesce(sum(p.amount_minor),0)::bigint
    into v_paid_total_after
  from public.payments p
  where p.student_id=v_student_id
    and p.status::text in ('confirmed','reversal');

  if v_paid_total_after is distinct from v_paid_total_before then
    raise exception 'Obligation removal unexpectedly changed the student paid total';
  end if;

  perform public.write_audit(
    'obligation_removed',
    'obligation',
    p_obligation_id::text,
    trim(p_reason),
    v_before,
    jsonb_build_object(
      'removed',true,
      'removed_obligation_ids',to_jsonb(v_delete_order),
      'removed_obligation_count',cardinality(v_delete_order),
      'allocation_rows_removed',v_allocation_rows,
      'released_allocation_net_minor',v_allocation_net,
      'reallocated_to_other_obligations_minor',v_reallocated,
      'available_credit_minor',v_available_credit,
      'net_paid_total_before_minor',v_paid_total_before,
      'net_paid_total_after_minor',v_paid_total_after,
      'paid_total_changed',false,
      'removed_late_fee_parent_ids',v_late_fee_parent_ids
    )
  );

  return jsonb_build_object(
    'success',true,
    'student_id',v_student_id,
    'removed_obligation_id',p_obligation_id,
    'removed_obligation_count',cardinality(v_delete_order),
    'allocation_rows_removed',v_allocation_rows,
    'released_allocation_net_minor',v_allocation_net,
    'reallocated_to_other_obligations_minor',v_reallocated,
    'available_credit_minor',v_available_credit,
    'net_paid_total_before_minor',v_paid_total_before,
    'net_paid_total_after_minor',v_paid_total_after,
    'paid_total_changed',false
  );
end
$function$;

insert into supabase_migrations.schema_migrations(version,name)
values('20261230133500','reconcile_after_student_obligation_removal')
on conflict (version) do nothing;

commit;
