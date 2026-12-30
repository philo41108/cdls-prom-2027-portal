-- 20261230191500_revoke_table_level_truncate_from_clients.sql
--
-- Defect: every table in public carries TRUNCATE, REFERENCES and TRIGGER for
-- the anon and authenticated roles. PostgREST cannot issue any of those, so
-- nothing is reachable through the API today, but a signed-in student holds
-- TRUNCATE on payments, obligations, students and the rest. One invoker-rights
-- function that ever runs attacker-supplied SQL turns that into an empty
-- ledger.
--
-- This migration removes those three table-level privileges from anon,
-- authenticated and PUBLIC on every table in public. SELECT, INSERT, UPDATE and
-- DELETE grants are untouched, as are the owners' and service_role's.
--
-- Callers: none. No function or policy depends on these grants; RLS and the
-- SECURITY DEFINER functions are unaffected.
--
-- Existing data: nothing is rewritten.

do $do$
declare
  r record;
begin
  for r in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid=c.relnamespace
    where n.nspname='public' and c.relkind in ('r','p','v','m')
    order by c.relname
  loop
    execute format('revoke truncate, references, trigger on public.%I from public, anon, authenticated', r.relname);
  end loop;
end $do$;
