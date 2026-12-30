-- 20261230180000_committee_password_reset_requires_change.sql
--
-- Defect: public.admin_reset_committee_password issued a new temporary password
-- and revoked the account's sessions, but never set profiles.must_change_password.
-- Student creation and the student reset flow both set that flag, so a student
-- with a temporary password is made to choose a new one at first sign-in. A
-- committee member was not: the temporary password kept working indefinitely,
-- which is the whole point of calling it temporary.
--
-- This restates the function with the flag set in the same transaction as the
-- password change, records the flag in the audit row, and returns it so the
-- account management screen can say so. Nothing else about the function changes:
-- the same permission check, the same 24-character password from the same
-- alphabet, the same session revoke, the same audit key, the same return fields
-- plus one.
--
-- Existing data: no row is rewritten by this migration. Accounts reset before it
-- keep whatever flag they had; the next reset sets it.

do $guard$
begin
  if not exists(
    select 1 from information_schema.columns
    where table_schema='public' and table_name='profiles' and column_name='must_change_password'
  ) then
    raise exception 'public.profiles.must_change_password is missing: this migration is written for the current schema';
  end if;
  if position('must_change_password' in (
    select p.prosrc from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='admin_reset_committee_password'
  ))>0 then
    raise exception 'admin_reset_committee_password already sets must_change_password';
  end if;
end $guard$;

create or replace function public.admin_reset_committee_password(p_profile_id uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v_actor uuid := public.require_permission('manage_committee_accounts'); v_profile public.profiles%rowtype; v_pw text; v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%'; i int; v_revoked integer;
begin
 select * into v_profile from public.profiles where id = p_profile_id for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role = 'student'::public.app_role then raise exception 'Use the student reset flow for student accounts.'; end if;
 v_pw := '';
 for i in 1..24 loop
  v_pw := v_pw || substr(v_alpha, 1 + (get_byte(extensions.gen_random_bytes(1),0) % length(v_alpha)), 1);
 end loop;
 update auth.users set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')), updated_at = now() where id = p_profile_id;
 if not found then raise exception 'This account has no sign-in record.'; end if;

 -- A temporary password nobody is forced to change is not temporary.
 update public.profiles set must_change_password = true, updated_at = now() where id = p_profile_id;

 -- A reset that leaves the old sessions alive has not locked anyone out.
 delete from auth.sessions where user_id = p_profile_id;
 get diagnostics v_revoked = row_count;

 perform public.write_audit(
   'committee_password_reset','profile',p_profile_id::text,'Password reset by committee manager',
   null, jsonb_build_object('sessions_revoked',v_revoked,'target_role',v_profile.role,'must_change_password',true)
 );

 return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'password',v_pw,'sessions_revoked',v_revoked,'must_change_password',true);
end
$function$;

revoke all on function public.admin_reset_committee_password(uuid) from public, anon;
grant execute on function public.admin_reset_committee_password(uuid) to authenticated;
