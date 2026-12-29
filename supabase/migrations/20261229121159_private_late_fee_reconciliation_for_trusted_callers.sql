-- Private reconciliation entry point for trusted SECURITY DEFINER callers.
-- The public ledger RPC remains permission-checked and continues to return ledger data.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create or replace function private.reconcile_student_late_fees(p_student_id uuid)
returns void
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_parent record;
  v_fee record;
  v_fee_minor bigint;
  v_grace date;
  v_overdue boolean;
  v_actor uuid:=auth.uid();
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
          select sum(a.amount_minor)
          from public.payment_allocations a join public.payments p on p.id=a.payment_id
          where a.obligation_id=v_parent.id
            and p.status::text in ('confirmed','reversal')
            and p.payment_date<=v_parent.due_at
        ),0),
        0
      )>0
      and coalesce(v_fee_minor,0)>0;

    if v_overdue then
      select o.id into v_fee from public.obligations o
      where o.student_id=p_student_id and o.obligation_type='late_fee'
        and o.parent_obligation_id=v_parent.id
      order by o.created_at,o.id limit 1 for update;

      if v_fee.id is null then
        insert into public.obligations(
          student_id,deposit_round_id,obligation_type,parent_obligation_id,
          description,amount_minor,due_at,created_by
        ) values(
          p_student_id,v_parent.deposit_round_id,'late_fee',v_parent.id,
          'Late fee: '||v_parent.description,v_fee_minor,current_date,v_actor
        ) returning id into v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_assessed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'amount_minor',v_fee_minor)
        );
      end if;
    else
      for v_fee in
        select o.id from public.obligations o
        where o.student_id=p_student_id and o.obligation_type='late_fee'
          and o.parent_obligation_id=v_parent.id
        order by o.id for update
      loop
        if exists(select 1 from public.obligations child where child.parent_obligation_id=v_fee.id) then
          raise exception 'Cannot remove automatic late fee % because another obligation depends on it',v_fee.id;
        end if;

        delete from public.payment_allocations where obligation_id=v_fee.id;
        delete from public.obligation_waiver_reinstatements r
        using public.obligation_waivers w
        where r.waiver_id=w.id and w.obligation_id=v_fee.id;
        delete from public.obligation_waivers where obligation_id=v_fee.id;

        perform public.write_audit(
          'automatic_late_fee_removed','obligation',v_fee.id::text,null,null,
          jsonb_build_object('student_id',p_student_id,'parent_obligation_id',v_parent.id,'reason','parent_no_longer_overdue')
        );
        delete from public.obligations where id=v_fee.id;
      end loop;
    end if;
  end loop;
end
$function$;

revoke all on function private.reconcile_student_late_fees(uuid) from public,anon,authenticated;

create or replace function public.record_confirmed_payment(
 p_student_id uuid,p_amount_minor bigint,p_payment_method public.payment_method,
 p_payment_date date default current_date,p_payment_reference text default null,p_notes text default null
) returns uuid language plpgsql security definer set search_path='' as $function$
declare v_actor uuid:=public.require_permission('record_payments'); v_payment uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 or p_student_id is null then raise exception 'Student and positive payment amount required'; end if;
 perform 1 from public.students where id=p_student_id for update;
 if not found then raise exception 'Student not found'; end if;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(p_student_id,'confirmed',p_amount_minor,p_payment_method,p_payment_reference,coalesce(p_payment_date,current_date),p_notes,v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 perform public.write_audit('confirmed_payment_recorded','payment',v_payment::text,null,null,
  jsonb_build_object('student_id',p_student_id,'amount_minor',p_amount_minor,'payment_method',p_payment_method,'payment_date',coalesce(p_payment_date,current_date)));
 perform private.reconcile_student_late_fees(p_student_id);
 return v_payment;
end
$function$;

create or replace function public.approve_payment_proof(
 p_proof_id uuid,p_payment_method public.payment_method,p_payment_date date default current_date,
 p_payment_reference text default null,p_reviewer_note text default null
) returns uuid language plpgsql security definer set search_path='' as $function$
declare v_actor uuid:=public.require_permission('approve_proofs'); v_proof public.payment_proofs%rowtype; v_payment uuid;
begin
 select * into v_proof from public.payment_proofs where id=p_proof_id for update;
 if not found then raise exception 'Payment proof not found'; end if;
 if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
 perform 1 from public.students where id=v_proof.student_id for update;
 insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
 values(v_proof.student_id,'confirmed',v_proof.claimed_amount_minor,p_payment_method,p_payment_reference,
 coalesce(p_payment_date,current_date),
 concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
 returning id into v_payment;
 perform public.allocate_payment_oldest_first_internal(v_payment);
 update public.payment_proofs set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
 reviewed_at=now(),resulting_payment_id=v_payment where id=p_proof_id;
 perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
 jsonb_build_object('status','pending'),jsonb_build_object('status','approved','payment_id',v_payment));
 perform private.reconcile_student_late_fees(v_proof.student_id);
 return v_payment;
end
$function$;
