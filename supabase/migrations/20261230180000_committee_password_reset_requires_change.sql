-- A committee password reset issues a temporary password.
-- The account must be forced to choose its own password at the next sign-in,
-- exactly as student logins and reset links already do.

create or replace function public.admin_reset_committee_password(p_profile_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid := public.require_permission('manage_committee_accounts');
  v_profile public.profiles%rowtype;
  v_pw text;
  v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%';
  i int;
begin
  select * into v_profile from public.profiles where id = p_profile_id for update;
  if not found then raise exception 'Account not found'; end if;
  if v_profile.role = 'student'::public.app_role then
    raise exception 'Use the student reset flow for student accounts.';
  end if;

  v_pw := '';
  for i in 1..24 loop
    v_pw := v_pw || substr(v_alpha, 1 + (get_byte(extensions.gen_random_bytes(1),0) % length(v_alpha)), 1);
  end loop;

  update auth.users
     set encrypted_password = extensions.crypt(v_pw, extensions.gen_salt('bf')),
         updated_at = now()
   where id = p_profile_id;
  if not found then raise exception 'This account has no sign-in record.'; end if;

  -- The temporary password is single-use in effect: nothing else opens until
  -- the holder sets a password of their own.
  update public.profiles
     set must_change_password = true,
         updated_at = now()
   where id = p_profile_id;

  perform public.write_audit(
    'temporary_password_issued',
    'profile',
    p_profile_id::text,
    'Committee password reset',
    jsonb_build_object('must_change_password', v_profile.must_change_password),
    jsonb_build_object('must_change_password', true)
  );

  return jsonb_build_object(
    'success', true,
    'email', v_profile.email,
    'full_name', v_profile.full_name,
    'password', v_pw,
    'must_change_password', true
  );
end $function$;

revoke all on function public.admin_reset_committee_password(uuid) from public, anon, authenticated, service_role;
grant execute on function public.admin_reset_committee_password(uuid) to authenticated;
