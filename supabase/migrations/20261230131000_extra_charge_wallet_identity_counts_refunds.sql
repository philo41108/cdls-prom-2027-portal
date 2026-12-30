-- Item 8: the wallet identity must count refunds, so editing an extra charge
-- works for a student who has one.
--
-- Before: admin_update_student_extra_charge_amount asserted
--   wallet_allocated + available_credit = net_paid
-- where net_paid sums payments only. Available credit already has refunds taken
-- out of it, so for a student with any refund the two sides could never match and
-- the function raised "The student wallet did not reconcile. No changes were
-- saved." The feature was dead for every refunded student.
--
-- After: refunds are counted on the wallet side,
--   wallet_allocated + available_credit + refunds = net_paid
-- which is the same identity the ledger and the directory already use.
--
-- This edits the live body in place through pg_get_functiondef, so whatever else
-- the deployed function does is preserved. It is idempotent and raises without
-- changing anything if the identity line is not found.
--
-- Data impact on existing rows: none. Only the guard changes; no payment,
-- allocation, refund or obligation row is touched.

do $mig$
declare
  d text;
  d2 text;
begin
  d := pg_get_functiondef('public.admin_update_student_extra_charge_amount(uuid,bigint,text)'::regprocedure);

  if position('payment_refunds r where r.student_id=v_student_id' in d) > 0 then
    return;
  end if;

  d2 := regexp_replace(
    d,
    'v_wallet_total_after\s*:=\s*v_wallet_allocated_after\s*\+\s*v_credit\s*;',
    'v_wallet_total_after:=v_wallet_allocated_after+v_credit+coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=v_student_id),0);',
    'i'
  );

  if d2 = d then
    raise exception 'admin_update_student_extra_charge_amount: wallet identity line not found, nothing changed';
  end if;

  execute d2;
end
$mig$;
