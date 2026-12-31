-- 20261230190500_approval_above_claim_needs_a_reason.sql
--
-- Defect: approve_payment_proof records a payment for whatever amount the
-- reviewer approves. The only checks are that it is positive and that it is
-- only set on approval. Nothing compares it with the amount the student
-- claimed, so a mistyped approval (150000 for 1500) becomes a real payment a
-- hundred times too large, shows as a large credit, and passes the wallet
-- identity check, because that check compares allocations with payment totals,
-- not with what was owed.
--
-- This migration refuses an approval above the claimed amount unless the
-- reviewer writes a reason in the reviewer note, which the review dialog
-- already collects (field #review-note, sent as p_reviewer_note) and which is
-- already copied onto the payment's notes. No new argument, no signature
-- change, no frontend change.
--
-- Callers of approve_payment_proof: the frontend only (RPC). No database
-- function calls it. Signature, defaults and grants are unchanged.
--
-- Existing data: nothing is rewritten. Only a future approval is refused.

do $guard$
declare
  v_def text;
  v_anchor constant text := '  if v_amount is null or v_amount<=0 then raise exception ''Approved amount must be positive''; end if;';
begin
  v_def := pg_get_functiondef('public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)'::regprocedure);
  if position('is more than the' in v_def) > 0 then
    raise exception 'approve_payment_proof already refuses an approval above the claim: this migration has been applied';
  end if;
  if position(v_anchor in v_def) = 0 then
    raise exception 'Anchor not found in the live approve_payment_proof body: it changed since this migration was written, stopping';
  end if;

  v_def := replace(
    v_def,
    v_anchor,
    v_anchor || E'\n' ||
    '  if v_proof.claimed_amount_minor is not null' || E'\n' ||
    '     and v_amount > v_proof.claimed_amount_minor' || E'\n' ||
    '     and coalesce(btrim(p_reviewer_note),'''')='''' then' || E'\n' ||
    '    raise exception ''Approved amount % is more than the % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', v_amount, v_proof.claimed_amount_minor;' || E'\n' ||
    '  end if;'
  );

  execute v_def;
end $guard$;
