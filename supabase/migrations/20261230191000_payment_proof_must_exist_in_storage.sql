-- 20261230191000_payment_proof_must_exist_in_storage.sql
--
-- Defect: submit_payment_proof and admin_submit_payment_proof check that the
-- storage path sits in the student's own folder and nothing else. A proof row
-- can therefore exist with no object behind it, and the committee can approve
-- a payment whose evidence link leads nowhere.
--
-- This migration adds one helper that asks storage whether the object exists,
-- and calls it from both submit paths before the proof row is written. The
-- bucket is payment-proofs, which is where the student page uploads.
--
-- Callers: the frontend only, both RPCs. No database function calls either.
-- Signatures and grants are unchanged.
--
-- Existing data: nothing is rewritten. A future submission with no uploaded
-- file is refused with a message that says to upload first.

create or replace function private.payment_proof_object_exists(p_path text)
 returns boolean
 language sql
 stable
 security definer
 set search_path TO ''
as $function$
  select exists(
    select 1 from storage.objects o
    where o.bucket_id='payment-proofs' and o.name=p_path
  );
$function$;

revoke all on function private.payment_proof_object_exists(text) from public, anon, authenticated;

do $guard$
declare
  v_def text;
  v_anchor_student constant text := ' if split_part(p_storage_path,''/'',1)<>v_student::text then raise exception ''Proof must be in student folder'' using errcode=''42501''; end if;';
  v_anchor_admin constant text := '    raise exception ''Proof file must be stored in the impersonated student folder'';' || E'\n' || '  end if;';
  v_check constant text := E'\n if not private.payment_proof_object_exists(trim(p_storage_path)) then raise exception ''The proof file is not in storage yet. Upload the file, then submit.''; end if;';
  v_check_admin constant text := E'\n  if not private.payment_proof_object_exists(trim(p_storage_path)) then raise exception ''The proof file is not in storage yet. Upload the file, then submit.''; end if;';
begin
  v_def := pg_get_functiondef('public.submit_payment_proof(bigint,text,text)'::regprocedure);
  if position('payment_proof_object_exists' in v_def) > 0 then
    raise exception 'submit_payment_proof already checks storage: this migration has been applied';
  end if;
  if position(v_anchor_student in v_def) = 0 then
    raise exception 'Anchor not found in the live submit_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_anchor_student, v_anchor_student || v_check);

  v_def := pg_get_functiondef('public.admin_submit_payment_proof(bigint,text,text)'::regprocedure);
  if position(v_anchor_admin in v_def) = 0 then
    raise exception 'Anchor not found in the live admin_submit_payment_proof body: it changed since this migration was written, stopping';
  end if;
  execute replace(v_def, v_anchor_admin, v_anchor_admin || v_check_admin);
end $guard$;
