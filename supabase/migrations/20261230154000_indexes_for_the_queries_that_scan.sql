-- 20261230154000_indexes_for_the_queries_that_scan.sql
--
-- Three foreign keys have no supporting index, so the queries that filter on
-- them read the whole table, and every delete of the referenced row has to scan
-- the child table to enforce the constraint. Each index below names the queries
-- it serves; they are the ones I found by reading every function body in the
-- database and matching it against pg_index.
--
-- Existing data: no row is rewritten. The indexes are built on tables that hold
-- a few hundred rows today.

-- 1. obligations(deposit_round_id)
--    admin_delete_deposit_round      where deposit_round_id = p_round_id
--    admin_get_deposit_round_audience where deposit_round_id = p_round_id
--    admin_update_deposit_round_audience where deposit_round_id = p_round_id
--    and the ON DELETE RESTRICT check when a deposit round is removed.
create index if not exists obligations_round_idx
  on public.obligations (deposit_round_id);

-- 2. impersonation_sessions(student_id)
--    start_student_impersonation / end_student_impersonation and
--    admin_get_impersonated_student_portal_data filter on student_id, and the
--    ON DELETE RESTRICT check when a student row is deleted scans this table.
create index if not exists impersonation_sessions_student_idx
  on public.impersonation_sessions (student_id);

-- 3. audit_logs(impersonated_student_id)
--    audit_logs only grows, and deleting a student row makes Postgres scan all
--    of it to apply ON DELETE SET NULL on this column. The dossier and the audit
--    page also read impersonation history by student.
create index if not exists audit_logs_impersonated_student_idx
  on public.audit_logs (impersonated_student_id);

-- Not added, with the reason: obligations(parent_obligation_id) is covered for
-- the only rows that use it (late fees) by the partial unique index
-- one_late_fee_per_parent, and obligations, impersonation_sessions and
-- students are small enough today that a wider index set would cost more in
-- write time than it saves in reads.
