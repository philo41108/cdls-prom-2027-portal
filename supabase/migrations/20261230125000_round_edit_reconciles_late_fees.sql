-- Item 6: editing a round's deadline must re-run late-fee reconciliation for
-- every student in that round, the way admin_update_student_obligation_due_date
-- already does for one student.
--
-- Before: edit_deposit_round moved deposit_rounds.due_at and every instalment's
-- due_at and stopped. A fee assessed before the edit stayed behind when the
-- deadline was pushed forward, and no fee appeared when the deadline was pulled
-- in. The per-student version was fixed on 2026-12-30; the round version was not.
--
-- After: the same reconciliation (private.reconcile_student_late_fees) and the
-- credit reallocation run once per affected student, after the obligations are
-- moved and before the audit row is written.
--
-- This edits the live body in place through pg_get_functiondef instead of
-- replacing it, so whatever else the deployed function does is preserved. It is
-- idempotent: if the reconciliation call is already present it does nothing, and
-- it raises (changing nothing) if the anchor text is missing.
--
-- Data impact on existing rows: re-running reconciliation after a deadline edit
-- can create a fee for a student who is now late, and, until the never-delete
-- fix lands, can remove a fee whose parent is no longer overdue. No payment,
-- allocation or waiver row is changed by the edit itself.

do $mig$
declare
  d text;
  d2 text;
  anchor text := 'perform public.write_audit(''deposit_round_edited''';
  injected text :=
    'perform private.reconcile_student_late_fees(s.student_id) from (select distinct student_id from public.obligations where deposit_round_id = p_round_id) s; '
    || 'perform public.allocate_student_credit_oldest_first_internal(s.student_id) from (select distinct student_id from public.obligations where deposit_round_id = p_round_id) s; ';
begin
  d := pg_get_functiondef('public.edit_deposit_round(uuid,text,text,bigint,date,bigint,text)'::regprocedure);

  if position('reconcile_student_late_fees' in d) > 0 then
    return;
  end if;

  if position(anchor in d) = 0 then
    raise exception 'edit_deposit_round: expected audit anchor not found, nothing changed';
  end if;

  d2 := replace(d, anchor, injected || anchor);
  execute d2;
end
$mig$;
