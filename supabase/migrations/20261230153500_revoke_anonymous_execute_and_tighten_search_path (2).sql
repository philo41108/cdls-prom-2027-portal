-- 20261230153500_revoke_anonymous_execute_and_tighten_search_path.sql
--
-- Defect: five SECURITY DEFINER functions were executable by anyone, because
-- they were created without a revoke and therefore carried the default EXECUTE
-- to PUBLIC. Two of them are money and account functions:
--   public.approve_payment_proof(uuid,payment_method,date,text,text,bigint)
--   public.admin_set_committee_active(uuid,boolean,text)
-- plus public.admin_student_directory(), public.student_directory_rows() and the
-- trigger function private.remove_round_audience_member_on_obligation_delete().
-- Each has its own permission check inside, so an anonymous caller got a
-- refusal rather than data, but an anonymous caller should never reach a
-- SECURITY DEFINER money function at all. student_directory_rows() also ran with
-- search_path=public, so an unqualified name inside it would resolve through the
-- caller's schema instead of being pinned.
--
-- This migration:
--   1. revokes PUBLIC and anon EXECUTE from all five, granting authenticated
--      only where a signed-in caller legitimately needs it;
--   2. pins student_directory_rows() to search_path='' (its body is already
--      fully schema-qualified);
--   3. removes the leftover anon table privileges (TRUNCATE, REFERENCES,
--      TRIGGER, MAINTAIN) that Supabase's default grants left on three tables.
--      Row level security does not apply to TRUNCATE, so the grant was a real
--      hole even though nothing legitimate used it.
--
-- Existing data: no row is rewritten. Signed-in committee and student callers
-- keep exactly the access they had.

revoke all on function public.approve_payment_proof(uuid,public.payment_method,date,text,text,bigint) from public, anon;
grant execute on function public.approve_payment_proof(uuid,public.payment_method,date,text,text,bigint) to authenticated;

revoke all on function public.admin_set_committee_active(uuid,boolean,text) from public, anon;
grant execute on function public.admin_set_committee_active(uuid,boolean,text) to authenticated;

revoke all on function public.admin_student_directory() from public, anon;
grant execute on function public.admin_student_directory() to authenticated;

revoke all on function public.student_directory_rows() from public, anon;
grant execute on function public.student_directory_rows() to authenticated;

revoke all on function private.remove_round_audience_member_on_obligation_delete() from public, anon, authenticated;

alter function public.student_directory_rows() set search_path = '';

revoke truncate, references, trigger on table
  public.obligation_waiver_reinstatements,
  public.deposit_round_audience_members,
  public.student_financial_directory
from anon;
