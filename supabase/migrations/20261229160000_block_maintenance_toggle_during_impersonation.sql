create or replace function public.set_student_portal_maintenance(p_enabled boolean)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare
  v_role public.app_role;
  v_actor uuid := (select auth.uid());
  v_before boolean;
  v_after boolean := coalesce(p_enabled,false);
  v_now timestamptz := now();
begin
  v_role := public.current_app_role();
  if v_actor is null or v_role not in ('committee_member'::public.app_role,'super_admin'::public.app_role) then
    raise exception 'Only active committee members and super admins can change student portal maintenance.';
  end if;
  if exists (select 1 from public.impersonation_sessions s
             where s.admin_user_id=v_actor and s.ended_at is null) then
    raise exception 'Student portal maintenance cannot be changed during an impersonation session.';
  end if;

  select coalesce((s.setting_value #>> '{}')::boolean,false)
    into v_before from public.settings s
   where s.setting_key='student_portal_maintenance' for update;
  if not found then
    insert into public.settings(setting_key,setting_value,description,updated_by,updated_at)
    values ('student_portal_maintenance',to_jsonb(v_after),
      'Temporarily hide student portal pages; does not restrict direct API access.',v_actor,v_now);
  else
    update public.settings set setting_value=to_jsonb(v_after),updated_by=v_actor,updated_at=v_now
    where setting_key='student_portal_maintenance';
  end if;
  perform public.write_audit(
    'student_portal_maintenance_changed','setting','student_portal_maintenance',
    case when v_after then 'Student portal maintenance enabled' else 'Student portal maintenance disabled' end,
    jsonb_build_object('enabled',coalesce(v_before,false)),
    jsonb_build_object('enabled',v_after),null,
    jsonb_build_object('actor_role',v_role::text,'changed_at',v_now)
  );
  return jsonb_build_object('enabled',v_after,'updated_by',v_actor,'updated_at',v_now);
end
$$;
revoke all on function public.set_student_portal_maintenance(boolean) from public,anon;
grant execute on function public.set_student_portal_maintenance(boolean) to authenticated;
