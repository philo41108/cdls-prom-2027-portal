-- Approving a proof recorded exactly the amount the student claimed. The
-- reviewer must be able to accept a different figure - a transfer that arrived
-- short, or one that covered two instalments - so the approval now takes an
-- approved amount, defaults to the claimed figure when none is given, stores it
-- on the proof row beside the claimed figure, and records the payment for the
-- approved amount so the allocation, the credit and the late-fee reconcile all
-- work from the accepted figure.

begin;

alter table public.payment_proofs add column if not exists approved_amount_minor bigint;

create or replace function public.approve_payment_proof(
  p_proof_id uuid,
  p_payment_method public.payment_method,
  p_payment_date date default current_date,
  p_payment_reference text default null,
  p_reviewer_note text default null,
  p_approved_amount_minor bigint default null
) returns uuid language plpgsql security definer set search_path to '' as $function$
declare
  v_actor uuid:=public.require_permission('approve_proofs');
  v_proof public.payment_proofs%rowtype;
  v_payment uuid;
  v_amount bigint;
begin
  select * into v_proof from public.payment_proofs where id=p_proof_id for update;
  if not found then raise exception 'Payment proof not found'; end if;
  if v_proof.status<>'pending' then raise exception 'Only pending proofs can be approved'; end if;
  v_amount:=coalesce(p_approved_amount_minor,v_proof.claimed_amount_minor);
  if v_amount is null or v_amount<=0 then raise exception 'Approved amount must be positive'; end if;
  perform 1 from public.students where id=v_proof.student_id for update;
  insert into public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
  values(v_proof.student_id,'confirmed',v_amount,p_payment_method,p_payment_reference,
   coalesce(p_payment_date,current_date),
   concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
  returning id into v_payment;
  perform public.allocate_payment_oldest_first_internal(v_payment);
  update public.payment_proofs set status='approved',reviewer_note=p_reviewer_note,reviewed_by=v_actor,
    reviewed_at=now(),resulting_payment_id=v_payment,approved_amount_minor=v_amount where id=p_proof_id;
  perform public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
    jsonb_build_object('status','pending','claimed_amount_minor',v_proof.claimed_amount_minor),
    jsonb_build_object('status','approved','payment_id',v_payment,'claimed_amount_minor',v_proof.claimed_amount_minor,'approved_amount_minor',v_amount));
  perform private.reconcile_student_late_fees(v_proof.student_id);
  return v_payment;
end $function$;

drop function if exists public.approve_payment_proof(uuid, public.payment_method, date, text, text);

insert into supabase_migrations.schema_migrations(version,name)
values('20261230141500','approve_payment_proof_amount')
on conflict (version) do nothing;

commit;
