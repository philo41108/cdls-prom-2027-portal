-- 20261230154500_revoke_sessions_for_committee_accounts.sql
--
-- Defect: session revoke only worked for students. admin_revoke_user_sessions
-- required super admin and refused any target that was not a student, and
-- admin_reset_committee_password set a new password but left every existing
-- session of that committee account alive, so resetting a committee password
-- did not end the sessions it was meant to end.
--
-- What this migration does:
--   1. admin_revoke_user_sessions accepts a committee or super admin target when
--      the caller holds manage_committee_accounts. Student targets keep the old
--      rule exactly: super admin only. It also refuses a caller revoking their
--      own sessions, and it keeps the existing audit action key for students
--      while writing committee_sessions_revoked for the new case.
--   2. admin_reset_committee_password revokes the target's sessions as part of
--      the reset and records the reset in the audit log, which it did not do
--      before. The password is still returned to the caller once, as now.
--
-- Existing data: no row is rewritten. Sessions already revoked stay revoked;
-- nothing is re-run.

do $guard$
declare
  v_checks text[][]:=array[
    ['public.admin_revoke_user_sessions(uuid)','if not exists(select 1 from public.profiles where id=p_user_id and role=''student'') then raise exception ''Student account not found''; end if;'],
    ['public.admin_reset_committee_password(uuid)','return jsonb_build_object(''success'',true,''email'',v_profile.email,''full_name'',v_profile.full_name,''password'',v_pw);']
  ];
  i integer;
begin
  for i in 1..array_length(v_checks,1) loop
    if position(v_checks[i][2] in pg_get_functiondef(v_checks[i][1]::regprocedure))=0 then
      raise exception 'Migration written against a live body that has changed since: %', v_checks[i][1];
    end if;
  end loop;
end $guard$;

create or replace function public.admin_revoke_user_sessions(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid:=(select auth.uid());
  v_role public.app_role;
  v_count integer;
  v_action text;
  v_reason text;
begin
  if v_actor is null then
    raise exception 'Authentication required' using errcode='28000';
  end if;
  if v_actor=p_user_id then
    raise exception 'You cannot revoke your own sessions';
  end if;

  select p.role into v_role from public.profiles p where p.id=p_user_id and p.is_active;
  if v_role is null then
    raise exception 'Account not found';
  end if;

  if v_role='student'::public.app_role then
    -- Students: unchanged, super admin only.
    perform public.require_super_admin();
    v_action:='student_sessions_revoked';
    v_reason:='Temporary password reset';
  else
    -- Committee and super admin accounts: whoever manages committee accounts.
    perform public.require_permission('manage_committee_accounts');
    v_action:='committee_sessions_revoked';
    v_reason:='Committee session revoked';
  end if;

  delete from auth.sessions where user_id=p_user_id;
  get diagnostics v_count=row_count;

  perform public.write_audit(
    v_action,'profile',p_user_id::text,v_reason,null,
    jsonb_build_object('sessions_revoked',v_count,'target_role',v_role)
  );
  return v_count;
end $function$;

revoke all on function public.admin_revoke_user_sessions(uuid) from public, anon;
grant execute on function public.admin_revoke_user_sessions(uuid) to authenticated;

create or replace function public.admin_reset_committee_password(p_profile_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

 -- A reset that leaves the old sessions alive has not locked anyone out.
 delete from auth.sessions where user_id = p_profile_id;
 get diagnostics v_revoked = row_count;

 perform public.write_audit(
   'committee_password_reset','profile',p_profile_id::text,'Password reset by committee manager',
   null, jsonb_build_object('sessions_revoked',v_revoked,'target_role',v_profile.role)
 );

 return jsonb_build_object('success',true,'email',v_profile.email,'full_name',v_profile.full_name,'password',v_pw,'sessions_revoked',v_revoked);
end $function$;

revoke all on function public.admin_reset_committee_password(uuid) from public, anon;
grant execute on function public.admin_reset_committee_password(uuid) to authenticated;
