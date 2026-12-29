-- Auth deletion must be able to remove the staff profile while preserving
-- business records. Attribution columns become nullable and are detached,
-- never cascaded, so historical financial rows remain intact.
alter table public.profiles drop constraint profiles_id_fkey;
alter table public.profiles add constraint profiles_id_fkey
 foreign key (id) references auth.users(id) on delete cascade;

alter table public.role_permissions drop constraint role_permissions_updated_by_fkey;
alter table public.role_permissions add constraint role_permissions_updated_by_fkey
 foreign key (updated_by) references public.profiles(id) on delete set null;

alter table public.user_permission_overrides alter column updated_by drop not null;
alter table public.user_permission_overrides drop constraint user_permission_overrides_updated_by_fkey;
alter table public.user_permission_overrides add constraint user_permission_overrides_updated_by_fkey
 foreign key (updated_by) references public.profiles(id) on delete set null;

alter table public.deposit_rounds alter column created_by drop not null;
alter table public.deposit_rounds drop constraint deposit_rounds_created_by_fkey;
alter table public.deposit_rounds add constraint deposit_rounds_created_by_fkey
 foreign key (created_by) references public.profiles(id) on delete set null;

alter table public.obligations drop constraint obligations_created_by_fkey;
alter table public.obligations add constraint obligations_created_by_fkey
 foreign key (created_by) references public.profiles(id) on delete set null;

alter table public.obligation_waivers alter column created_by drop not null;
alter table public.obligation_waivers drop constraint obligation_waivers_created_by_fkey;
alter table public.obligation_waivers add constraint obligation_waivers_created_by_fkey
 foreign key (created_by) references public.profiles(id) on delete set null;

alter table public.payments alter column recorded_by drop not null;
alter table public.payments drop constraint payments_recorded_by_fkey;
alter table public.payments add constraint payments_recorded_by_fkey
 foreign key (recorded_by) references public.profiles(id) on delete set null;

alter table public.payment_proofs drop constraint payment_proofs_reviewed_by_fkey;
alter table public.payment_proofs add constraint payment_proofs_reviewed_by_fkey
 foreign key (reviewed_by) references public.profiles(id) on delete set null;

alter table public.settings drop constraint settings_updated_by_fkey;
alter table public.settings add constraint settings_updated_by_fkey
 foreign key (updated_by) references public.profiles(id) on delete set null;

alter table public.audit_logs drop constraint audit_logs_actor_user_id_fkey;
alter table public.audit_logs add constraint audit_logs_actor_user_id_fkey
 foreign key (actor_user_id) references public.profiles(id) on delete set null;

alter table public.impersonation_sessions alter column admin_user_id drop not null;
alter table public.impersonation_sessions drop constraint impersonation_sessions_admin_user_id_fkey;
alter table public.impersonation_sessions add constraint impersonation_sessions_admin_user_id_fkey
 foreign key (admin_user_id) references public.profiles(id) on delete set null;

alter table public.obligation_waiver_reinstatements alter column created_by drop not null;
alter table public.obligation_waiver_reinstatements drop constraint obligation_waiver_reinstatements_created_by_fkey;
alter table public.obligation_waiver_reinstatements add constraint obligation_waiver_reinstatements_created_by_fkey
 foreign key (created_by) references public.profiles(id) on delete set null;

create or replace function public.admin_begin_committee_account_deletion(
 p_user_id uuid,p_confirm_name text,p_reason text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare
 v_actor uuid:=public.require_super_admin();
 v_target public.profiles%rowtype;
 v_admin_count integer;
 v_audit_id bigint;
begin
 perform pg_advisory_xact_lock(hashtextextended('committee-account-deletion',0));
 if p_user_id is null or p_user_id=v_actor then
   raise exception 'You cannot delete the account currently signed in';
 end if;
 if nullif(trim(coalesce(p_reason,'')),'') is null then
   raise exception 'A deletion reason is required';
 end if;
 select * into v_target from public.profiles where id=p_user_id for update;
 if not found then raise exception 'Committee account not found'; end if;
 if v_target.role not in ('committee_member'::public.app_role,'super_admin'::public.app_role) then
   raise exception 'Only committee accounts can be deleted here';
 end if;
 if v_target.full_name is distinct from trim(coalesce(p_confirm_name,'')) then
   raise exception 'Typed name does not match';
 end if;
 if not v_target.is_active then raise exception 'Committee account is already inactive'; end if;
 if v_target.role='super_admin'::public.app_role then
   select count(*) into v_admin_count from public.profiles
   where role='super_admin'::public.app_role and is_active;
   if v_admin_count<=1 then raise exception 'Cannot delete the last active administrator'; end if;
 end if;
 update public.profiles set is_active=false,updated_at=now() where id=p_user_id;
 v_audit_id:=public.write_audit(
  'committee_account_deletion_started','committee_account',p_user_id::text,
  trim(p_reason),
  jsonb_build_object('id',v_target.id,'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role,'is_active',true),
  jsonb_build_object('profile_inactive',true,'auth_deletion_pending',true,'profile_retained',true)
 );
 return jsonb_build_object('success',true,'audit_id',v_audit_id,'auth_user_id',p_user_id,
  'full_name',v_target.full_name,'email',v_target.email,'role',v_target.role);
end $$;
revoke all on function public.admin_begin_committee_account_deletion(uuid,text,text) from public,anon;
grant execute on function public.admin_begin_committee_account_deletion(uuid,text,text) to authenticated;
