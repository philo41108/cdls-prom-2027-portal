-- Preserve the student's claimed amount and record the amount actually approved.
ALTER TABLE public.payment_proofs
  ADD COLUMN IF NOT EXISTS approved_amount_minor bigint;

DROP FUNCTION IF EXISTS public.approve_payment_proof(uuid, public.payment_method, date, text, text);

CREATE OR REPLACE FUNCTION public.approve_payment_proof(
  p_proof_id uuid,
  p_payment_method public.payment_method,
  p_payment_date date DEFAULT CURRENT_DATE,
  p_payment_reference text DEFAULT NULL::text,
  p_reviewer_note text DEFAULT NULL::text,
  p_approved_amount_minor bigint DEFAULT NULL::bigint
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := public.require_permission('approve_proofs');
  v_proof public.payment_proofs%rowtype;
  v_payment uuid;
  v_approved_amount bigint;
BEGIN
  SELECT * INTO v_proof FROM public.payment_proofs WHERE id = p_proof_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payment proof not found'; END IF;
  IF v_proof.status <> 'pending' THEN RAISE EXCEPTION 'Only pending proofs can be approved'; END IF;

  v_approved_amount := coalesce(p_approved_amount_minor, v_proof.claimed_amount_minor);
  IF v_approved_amount IS NULL OR v_approved_amount <= 0 THEN
    RAISE EXCEPTION 'Approved amount must be greater than zero';
  END IF;

  PERFORM 1 FROM public.students WHERE id = v_proof.student_id FOR UPDATE;
  INSERT INTO public.payments(student_id,status,amount_minor,payment_method,payment_reference,payment_date,notes,recorded_by)
  VALUES(v_proof.student_id,'confirmed',v_approved_amount,p_payment_method,p_payment_reference,
    coalesce(p_payment_date,current_date),
    concat('Approved proof ',v_proof.id,case when p_reviewer_note is null then '' else ': '||p_reviewer_note end),v_actor)
  RETURNING id INTO v_payment;

  PERFORM public.allocate_payment_oldest_first_internal(v_payment);

  UPDATE public.payment_proofs
  SET status='approved',approved_amount_minor=v_approved_amount,reviewer_note=p_reviewer_note,
      reviewed_by=v_actor,reviewed_at=now(),resulting_payment_id=v_payment
  WHERE id=p_proof_id;

  PERFORM public.write_audit('payment_proof_approved','payment_proof',p_proof_id::text,null,
    jsonb_build_object('status','pending','claimed_amount_minor',v_proof.claimed_amount_minor),
    jsonb_build_object('status','approved','payment_id',v_payment,
      'claimed_amount_minor',v_proof.claimed_amount_minor,'approved_amount_minor',v_approved_amount));

  PERFORM private.reconcile_student_late_fees(v_proof.student_id);
  RETURN v_payment;
END
$function$;

REVOKE ALL ON FUNCTION public.approve_payment_proof(uuid, public.payment_method, date, text, text, bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_payment_proof(uuid, public.payment_method, date, text, text, bigint) TO authenticated;
