-- Delete a deposit round without changing cash records.
create or replace function public.admin_delete_deposit_round(
  p_round_id uuid,
  p_reason text default 'Deposit round deleted'
) returns jsonb
language plpgsql security definer set search_path=''
as $$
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

  return jsonb_build_object('success',true,'round_id',p_round_id,
    'obligation_count',cardinality(v_obligation_ids),'allocation_rows_removed',v_allocation_count,
    'allocation_net_minor_returned_to_credit',v_allocation_total,'payments_changed',false);
end $$;
revoke all on function public.admin_delete_deposit_round(uuid,text) from public,anon;
grant execute on function public.admin_delete_deposit_round(uuid,text) to authenticated;
