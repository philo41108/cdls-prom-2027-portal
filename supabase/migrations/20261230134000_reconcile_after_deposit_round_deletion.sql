-- Deleting a deposit round removed its obligations and returned the allocations
-- to the students' credit, but never re-ran the late-fee reconciliation, so the
-- fees that survived on the students' other instalments were left as they were.
-- This runs the reconciliation for each affected student before the credit is
-- reallocated, so freed credit lands on any fee the reconciliation restores.
--
-- The body below is the live definition of public.admin_delete_deposit_round
-- captured with pg_get_functiondef() on 2026-12-30; the repository copy in
-- 20261229235900_permissions_panel_capability_expansion.sql is byte-identical
-- apart from this insertion.

begin;

CREATE OR REPLACE FUNCTION public.admin_delete_deposit_round(p_round_id uuid, p_reason text DEFAULT 'Deposit round deleted'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=public.require_permission('delete_deposit_rounds');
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
    perform private.reconcile_student_late_fees(v_student_id);
    perform public.allocate_student_credit_oldest_first_internal(v_student_id);
  end loop;

  return jsonb_build_object('success',true,'round_id',p_round_id,
    'obligation_count',cardinality(v_obligation_ids),'allocation_rows_removed',v_allocation_count,
    'allocation_net_minor_returned_to_credit',v_allocation_total,'payments_changed',false);
end $function$
;

insert into supabase_migrations.schema_migrations(version,name)
values('20261230134000','reconcile_after_deposit_round_deletion')
on conflict (version) do nothing;

commit;
