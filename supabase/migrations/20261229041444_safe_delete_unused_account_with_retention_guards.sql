-- Safe permanent deletion for unused accounts only. Financial, proof,
-- audit, impersonation, or creator references are retained and block deletion.
-- This runs in one database transaction, including the auth.users delete.

CREATE OR REPLACE FUNCTION public.current_app_role()
 RETURNS public.app_role
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select p.role
 from public.profiles p
 where p.id=(select auth.uid())
   and p.is_active=true
   and p.must_change_password=false
$function$;
GRANT EXECUTE ON FUNCTION public.current_app_role() TO authenticated;

CREATE OR REPLACE FUNCTION public.require_super_admin()
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_actor uuid := (select auth.uid());
begin
 if v_actor is null or public.current_app_role() is distinct from 'super_admin'::public.app_role then
   raise exception 'Super Admin access required' using errcode='42501';
 end if;
 return v_actor;
end
$function$;
REVOKE ALL ON FUNCTION public.require_super_admin() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.admin_delete_unused_account(p_user_id uuid,p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_actor uuid := public.require_super_admin();
 v_profile public.profiles%rowtype;
 v_student_id uuid;
begin
 if p_user_id is null or p_user_id=v_actor then raise exception 'Select another account; you cannot delete your own account'; end if;
 if p_reason is null or length(trim(p_reason))=0 then raise exception 'A deletion reason is required'; end if;

 select * into v_profile from public.profiles where id=p_user_id for update;
 if not found then raise exception 'Account not found'; end if;
 if v_profile.role='super_admin' then raise exception 'Super Admin accounts cannot be deleted from this screen'; end if;

 select id into v_student_id from public.students where profile_id=p_user_id for update;
 if v_student_id is not null and (
   exists(select 1 from public.payments where student_id=v_student_id)
   or exists(select 1 from public.obligations where student_id=v_student_id)
   or exists(select 1 from public.payment_proofs where student_id=v_student_id)
   or exists(select 1 from public.impersonation_sessions where student_id=v_student_id)
   or exists(select 1 from public.audit_logs where impersonated_student_id=v_student_id)
 ) then
   raise exception 'This student has financial, proof, impersonation, or audit history. Deactivate the account instead; records are retained.';
 end if;

 if exists(select 1 from public.audit_logs where actor_user_id=p_user_id)
    or exists(select 1 from public.deposit_rounds where created_by=p_user_id)
    or exists(select 1 from public.impersonation_sessions where admin_user_id=p_user_id)
    or exists(select 1 from public.obligations where created_by=p_user_id)
    or exists(select 1 from public.obligation_waivers where created_by=p_user_id)
    or exists(select 1 from public.obligation_waiver_reinstatements where created_by=p_user_id)
    or exists(select 1 from public.payments where recorded_by=p_user_id)
    or exists(select 1 from public.payment_proofs where reviewed_by=p_user_id)
    or exists(select 1 from public.role_permissions where updated_by=p_user_id)
    or exists(select 1 from public.settings where updated_by=p_user_id)
    or exists(select 1 from public.user_permission_overrides where updated_by=p_user_id) then
   raise exception 'This account is referenced by retained audit or financial records. Deactivate the account instead; records are retained.';
 end if;

 perform public.write_audit(
   'account_deleted','profile',p_user_id::text,trim(p_reason),
   jsonb_build_object('full_name',v_profile.full_name,'email',v_profile.email,'role',v_profile.role),
   jsonb_build_object('deleted',true),null,null
 );
 if v_student_id is not null then delete from public.students where id=v_student_id; end if;
 delete from public.profiles where id=p_user_id;
 delete from auth.users where id=p_user_id;
 if not found then raise exception 'Auth account was not found during deletion'; end if;
 return jsonb_build_object('deleted',true,'user_id',p_user_id,'role',v_profile.role);
end
$function$;
REVOKE ALL ON FUNCTION public.admin_delete_unused_account(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.admin_delete_unused_account(uuid,text) TO authenticated;
