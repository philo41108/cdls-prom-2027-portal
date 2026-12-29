-- BACKFILL - ALREADY APPLIED. Do not run this again.
--
-- public.edit_deposit_round was created by the migration Supabase recorded as
-- version 20261229011415 (name 20261229_requested_finance_student_exports), and
-- that migration never made it into this repo, so the function existed only in
-- production. This file carries its live definition so the repo and the database
-- agree on what a round edit does.
--
-- Only the edit_deposit_round statement is reproduced here. That recorded
-- migration is a 23KB script that also creates obligation_waiver_reinstatements,
-- obligation_outstanding_minor and the manual late-fee preview/assessment pair;
-- all of those are either superseded by later files in this folder or belong to
-- the base schema this repo still does not carry (see the note at the end).
--
-- Superseded in behaviour by 20261230020000_round_edit_carries_to_obligations,
-- which is the version that must win on a rebuild.
--
-- NOTE ON REBUILDING: this repo has no base schema. The fourteen migrations
-- Supabase recorded on 2026-12-28 (cdls_prom_2027_database_foundation_v1 and the
-- functions/security migrations after it) are not in this folder, and neither
-- are the tables they create. This file is a record of the live function, not a
-- step towards a working rebuild from empty.

CREATE OR REPLACE FUNCTION public.edit_deposit_round(p_round_id uuid, p_name text, p_description text, p_amount_minor bigint, p_due_at date, p_late_fee_minor bigint, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid:=public.require_permission('edit_payment_schedule'); v_old public.deposit_rounds%rowtype; v_has_allocations boolean;
begin
  if coalesce(trim(p_name),'')='' or p_amount_minor<=0 or p_late_fee_minor<0 or p_due_at is null or coalesce(trim(p_reason),'')='' then raise exception 'Invalid round details or missing reason'; end if;
  select * into v_old from public.deposit_rounds where id=p_round_id for update;
  if not found then raise exception 'Payment round not found'; end if;
  select exists(select 1 from public.payment_allocations a join public.obligations o on o.id=a.obligation_id where o.deposit_round_id=p_round_id and a.amount_minor>0) into v_has_allocations;
  if v_has_allocations and p_amount_minor<>v_old.amount_minor then raise exception 'Amount cannot change after payments have been allocated. Preserve allocations and create an adjustment round instead.'; end if;
  update public.deposit_rounds set name=trim(p_name),description=nullif(trim(p_description),''),amount_minor=p_amount_minor,due_at=p_due_at,late_fee_minor=p_late_fee_minor,updated_at=now() where id=p_round_id;
  update public.obligations set description=trim(p_name),due_at=p_due_at where deposit_round_id=p_round_id and obligation_type='instalment';
  perform public.write_audit('deposit_round_edited','deposit_round',p_round_id::text,trim(p_reason),to_jsonb(v_old),jsonb_build_object('name',trim(p_name),'description',p_description,'amount_minor',p_amount_minor,'due_at',p_due_at,'late_fee_minor',p_late_fee_minor));
end $function$

