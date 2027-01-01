-- A snapshot of the committee's default permissions, and a one-press way back
-- to it.
--
-- Additive only: this migration creates one new table and two new functions and
-- changes no existing row. The snapshot itself is captured once, separately,
-- from whatever the committee defaults are at the time it is taken.

create table if not exists public.committee_permission_defaults (
  permission_key text primary key references public.permission_catalog(permission_key) on delete cascade,
  is_enabled boolean not null,
  captured_at timestamptz not null default now(),
  captured_by uuid references public.profiles(id) on delete set null
);

-- Nothing reads this table directly: the page goes through the function below,
-- so there are no policies and no grants to anon or authenticated.
alter table public.committee_permission_defaults enable row level security;
revoke all on public.committee_permission_defaults from public, anon, authenticated;

-- What the snapshot holds, so the page can show it and compare against it.
create or replace function public.admin_committee_permission_defaults()
returns table(permission_key text, is_enabled boolean, captured_at timestamptz)
language plpgsql
security definer
set search_path = ''
as $function$
begin
  perform public.require_super_admin();
  return query
    select d.permission_key, d.is_enabled, d.captured_at
    from public.committee_permission_defaults d
    order by d.permission_key;
end $function$;

revoke all on function public.admin_committee_permission_defaults() from public, anon;
grant execute on function public.admin_committee_permission_defaults() to authenticated;

-- Put every committee default back to the snapshot in one call.
create or replace function public.reset_committee_permissions_to_defaults()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.require_super_admin();
  v_changed integer := 0;
  v_restored integer := 0;
begin
  if not exists (select 1 from public.committee_permission_defaults) then
    raise exception 'No permission snapshot has been captured yet';
  end if;

  update public.role_permissions rp
     set is_enabled = d.is_enabled,
         updated_by = v_actor,
         updated_at = now()
    from public.committee_permission_defaults d
   where rp.role = 'committee_member'
     and rp.permission_key = d.permission_key
     and rp.is_enabled is distinct from d.is_enabled;
  get diagnostics v_changed = row_count;

  insert into public.role_permissions(role, permission_key, is_enabled, updated_by, updated_at)
  select 'committee_member', d.permission_key, d.is_enabled, v_actor, now()
    from public.committee_permission_defaults d
   where not exists (
     select 1 from public.role_permissions rp
      where rp.role = 'committee_member'
        and rp.permission_key = d.permission_key
   );
  get diagnostics v_restored = row_count;

  perform public.write_audit(
    'committee_permissions_reset_to_defaults',
    'role_permission',
    null,
    'Reset to the captured defaults',
    null,
    jsonb_build_object('changed', v_changed, 'restored_missing', v_restored)
  );

  return jsonb_build_object('success', true, 'changed', v_changed, 'restored_missing', v_restored);
end $function$;

revoke all on function public.reset_committee_permissions_to_defaults() from public, anon;
grant execute on function public.reset_committee_permissions_to_defaults() to authenticated;
