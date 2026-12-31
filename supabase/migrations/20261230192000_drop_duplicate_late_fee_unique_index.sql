-- 20261230192000_drop_duplicate_late_fee_unique_index.sql
--
-- Defect: two identical partial unique indexes exist on the same column with
-- the same predicate: one_late_fee_per_parent and
-- obligations_one_late_fee_per_parent, both on obligations(parent_obligation_id)
-- where obligation_type='late_fee'. Every late fee insert pays for both, and
-- 20261230154000 reasons about only the first, so dropping the wrong one later
-- would silently remove the rule.
--
-- This migration drops obligations_one_late_fee_per_parent and keeps
-- one_late_fee_per_parent, the one the rest of the schema's comments name.
-- Neither is a constraint-backed index, so nothing depends on the name.
--
-- Callers: none. The surviving index enforces the same rule.
--
-- Existing data: nothing is rewritten. The duplicate is rebuilt from the
-- surviving index.

do $guard$
begin
  if not exists (select 1 from pg_indexes where schemaname='public' and indexname='one_late_fee_per_parent') then
    raise exception 'one_late_fee_per_parent is missing: stopping rather than leaving no unique index on late fees';
  end if;
end $guard$;

drop index if exists public.obligations_one_late_fee_per_parent;
