-- 20261230190000_waive_late_fee_skips_reversed_allocations.sql
--
-- Defect: waive_obligation_amount releases allocated money from a late fee by
-- deleting or part-reducing allocation rows. It walks rows from confirmed
-- payments, but a reversed payment leaves two rows on the obligation: the base
-- allocation and its reversal child, which references the base row with
-- ON DELETE RESTRICT (payment_allocations_reverses_allocation_id_fkey).
-- When a waiver's release reaches a base row that has a reversal child, the
-- delete aborts the whole waiver with a foreign-key error. When the take is
-- partial, the base row is reduced while the reversal child keeps its old
-- amount, so the pair no longer nets to zero and that student's wallet stops
-- reconciling. The extra-charge edit then fails later with "The student wallet
-- did not reconcile. No changes were saved."
--
-- The reversed pair already contributes zero to the obligation, so it is not
-- money to release. This migration excludes base rows that have a reversal
-- child from the release loop and changes nothing else: the outstanding
-- amount, the allocation total, the waiver row and the credit reallocation are
-- untouched.
--
-- Callers of waive_obligation_amount: the frontend only (RPC with obligation
-- id, amount and reason). No database function calls it, and its signature and
-- grants are unchanged, so the frontend call resolves exactly as before.
--
-- Existing data: nothing is rewritten. The only change is which allocation rows
-- a future waiver may release.

do $guard$
declare
  v_def text;
  v_anchor constant text := '  where a.obligation_id=p_obligation_id and p.status=''confirmed''';
begin
  v_def := pg_get_functiondef('public.waive_obligation_amount(uuid,bigint,text)'::regprocedure);
  if position('reverses_allocation_id=a.id' in v_def) > 0 then
    raise exception 'waive_obligation_amount already skips reversed allocations: this migration has been applied';
  end if;
  if position(v_anchor in v_def) = 0 then
    raise exception 'Anchor not found in the live waive_obligation_amount body: it changed since this migration was written, stopping';
  end if;

  v_def := replace(
    v_def,
    v_anchor,
    v_anchor || E'\n    and not exists (select 1 from public.payment_allocations r where r.reverses_allocation_id=a.id)'
  );

  execute v_def;
end $guard$;
