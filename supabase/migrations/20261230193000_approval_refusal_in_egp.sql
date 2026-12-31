-- 20261230193000_approval_refusal_in_egp.sql
--
-- Defect: the refusal added by 20261230190500 prints raw minor units, so a
-- committee member reads "120000 is more than the 100000". The portal shows
-- money in EGP everywhere else, and the person reading this message is the one
-- deciding whether the amount is right.
--
-- This migration changes the wording only: both amounts are formatted as EGP
-- with two decimals and thousands separators, so the message reads
-- "Approved amount EGP 1,200.00 is more than the EGP 1,000.00 the student
-- claimed. Write the reason in the reviewer note to approve it. No changes
-- were saved."
--
-- Callers of approve_payment_proof: the frontend only, no database caller.
-- Signature, defaults and grants are unchanged.
--
-- Existing data: nothing is rewritten. Only the text of a refusal changes.

do $guard$
declare
  v_def text;
  v_old constant text := 'raise exception ''Approved amount % is more than the % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', v_amount, v_proof.claimed_amount_minor;';
  v_new constant text := 'raise exception ''Approved amount EGP % is more than the EGP % the student claimed. Write the reason in the reviewer note to approve it. No changes were saved.'', to_char(v_amount/100.0,''FM999,999,990.00''), to_char(v_proof.claimed_amount_minor/100.0,''FM999,999,990.00'');';
begin
  v_def := pg_get_functiondef('public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)'::regprocedure);
  if position('Approved amount EGP %' in v_def) > 0 then
    raise exception 'approve_payment_proof already refuses in EGP: this migration has been applied';
  end if;
  if position(v_old in v_def) = 0 then
    raise exception 'Anchor not found in the live approve_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_old, v_new);
end $guard$;
