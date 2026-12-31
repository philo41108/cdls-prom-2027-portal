-- Every change to a committee default permission must carry a reason.
--
-- The permission page has always told the admin that "every change requires a
-- reason and is written to the audit log", but the function wrote the change
-- with no reason at all. The reason is now required by the function itself, so
-- a direct call cannot skip it either.

begin;

drop function if exists public.set_committee_role_permission(text, boolean);

create or replace function public.set_committee_role_permission(
  p_permission_key text,
  p_enabled boolean,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_actor uuid := public.require_super_admin();
  v_old boolean;
  v_reason text := nullif(trim(coalesce(p_reason, '')), '');
begin
  if v_reason is null then
    raise exception 'A reason is required';
  end if;
  if not exists(select 1 from public.permission_catalog where permission_key = p_permission_key) then
    raise exception 'Unknown permission key';
  end if;
  select is_enabled into v_old
    from public.role_permissions
   where role = 'committee_member' and permission_key = p_permission_key
   for update;
  insert into public.role_permissions(role, permission_key, is_enabled, updated_by, updated_at)
  values ('committee_member', p_permission_key, p_enabled, v_actor, now())
  on conflict(role, permission_key) do update
    set is_enabled = excluded.is_enabled,
        updated_by = excluded.updated_by,
        updated_at = now();
  perform public.write_audit(
    'committee_role_permission_changed',
    'role_permission',
    p_permission_key,
    v_reason,
    jsonb_build_object('is_enabled', v_old),
    jsonb_build_object('is_enabled', p_enabled)
  );
end $function$;

revoke all on function public.set_committee_role_permission(text, boolean, text)
  from public, anon, authenticated, service_role;
grant execute on function public.set_committee_role_permission(text, boolean, text)
  to authenticated;

commit;
