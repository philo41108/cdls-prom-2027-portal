-- Reproducible helper dependencies for late-fee reconciliation, student credit
-- allocation, and the admin student dossier. These helpers existed in the live
-- database but were absent from the tracked migration history.
--
-- Keep internal helpers non-executable by API roles. Only current_student_id,
-- has_permission, and the dossier RPC are exposed to authenticated callers.

CREATE OR REPLACE FUNCTION public.payment_unallocated_minor(p_payment_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select case when exists(
   select 1 from public.payments reversal
   where reversal.reverses_payment_id=p.id and reversal.status='reversal'
 )
 then 0::bigint
 else greatest(
   p.amount_minor-coalesce((
     select sum(a.amount_minor)
     from public.payment_allocations a
     where a.payment_id=p.id
   ),0),0
 )::bigint end
 from public.payments p
 where p.id=p_payment_id and p.status='confirmed'
$function$;
REVOKE ALL ON FUNCTION public.payment_unallocated_minor(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.current_student_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
 select s.id
 from public.students s
 join public.profiles p on p.id=s.profile_id
 where p.id=(select auth.uid())
   and p.is_active=true
   and p.must_change_password=false
   and s.is_active=true
$function$;
GRANT EXECUTE ON FUNCTION public.current_student_id() TO authenticated;

CREATE OR REPLACE FUNCTION public.has_permission(required_permission text)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id uuid := (select auth.uid());
  v_role public.app_role;
  v_override boolean;
  v_default boolean;
begin
  select p.role into v_role
  from public.profiles p
  where p.id=v_user_id and p.is_active=true and p.must_change_password=false;
  if v_role is null then return false; end if;
  if v_role='super_admin' then return true; end if;
  if v_role<>'committee_member' then return false; end if;
  select upo.is_enabled into v_override
  from public.user_permission_overrides upo
  where upo.user_id=v_user_id and upo.permission_key=required_permission;
  if found then return v_override; end if;
  select rp.is_enabled into v_default
  from public.role_permissions rp
  where rp.role=v_role and rp.permission_key=required_permission;
  return coalesce(v_default,false);
end;
$function$;
GRANT EXECUTE ON FUNCTION public.has_permission(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.require_permission(p_permission text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := (select auth.uid());
begin
  if v_actor is null then
    raise exception 'Authentication required' using errcode='28000';
  end if;
  if not exists(select 1 from public.profiles p where p.id=v_actor and p.is_active) then
    raise exception 'Active account required' using errcode='42501';
  end if;
  if not public.has_permission(p_permission) then
    raise exception 'Permission denied: %',p_permission using errcode='42501';
  end if;
  return v_actor;
end
$function$;
REVOKE ALL ON FUNCTION public.require_permission(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.write_audit(
 p_action_key text,p_entity_type text,p_entity_id text,
 p_reason text DEFAULT NULL::text,p_before jsonb DEFAULT NULL::jsonb,
 p_after jsonb DEFAULT NULL::jsonb,p_impersonated_student_id uuid DEFAULT NULL::uuid,
 p_metadata jsonb DEFAULT '{}'::jsonb
)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_id bigint;
  v_actor uuid := (select auth.uid());
begin
 insert into public.audit_logs(
   actor_type,actor_user_id,impersonated_student_id,action_key,
   entity_type,entity_id,reason,before_data,after_data,metadata
 )
 values(
   case when v_actor is null then 'system'::public.audit_actor_type else 'user'::public.audit_actor_type end,
   v_actor,p_impersonated_student_id,p_action_key,p_entity_type,p_entity_id,
   p_reason,p_before,p_after,coalesce(p_metadata,'{}'::jsonb)
 )
 returning id into v_id;
 return v_id;
end
$function$;
REVOKE ALL ON FUNCTION public.write_audit(text,text,text,text,jsonb,jsonb,uuid,jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_get_student_dossier(p_student_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor uuid := public.require_permission('view_financial_records');
  v_result jsonb;
begin
  perform 1 from public.get_student_money_ledger(p_student_id);

  select jsonb_build_object(
    'student',jsonb_build_object(
      'id',s.id,'student_number',s.student_number,'package_fee_minor',s.package_fee_minor,
      'is_active',s.is_active,'profile_id',p.id,'full_name',p.full_name,'email',p.email,'account_active',p.is_active
    ),
    'payments',coalesce((
      select jsonb_agg(to_jsonb(pay) order by pay.payment_date desc,pay.created_at desc)
      from public.payments pay where pay.student_id=s.id
    ),'[]'::jsonb),
    'available_credit_minor',coalesce((
      select sum(public.payment_unallocated_minor(pay.id))
      from public.payments pay where pay.student_id=s.id and pay.status='confirmed'
    ),0),
    'obligations',coalesce((
      select jsonb_agg(jsonb_build_object(
        'obligation',to_jsonb(o),
        'outstanding_minor',public.obligation_outstanding_minor(o.id),
        'allocations',(select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at),'[]'::jsonb) from public.payment_allocations a where a.obligation_id=o.id),
        'waivers',(select coalesce(jsonb_agg(jsonb_build_object(
          'waiver',to_jsonb(w),
          'reinstatements',(select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at),'[]'::jsonb) from public.obligation_waiver_reinstatements r where r.waiver_id=w.id)
        ) order by w.created_at),'[]'::jsonb) from public.obligation_waivers w where w.obligation_id=o.id)
      ) order by o.due_at desc)
      from public.obligations o where o.student_id=s.id
    ),'[]'::jsonb),
    'proofs',coalesce((
      select jsonb_agg(to_jsonb(pr) order by pr.submitted_at desc)
      from public.payment_proofs pr where pr.student_id=s.id
    ),'[]'::jsonb)
  )
  into v_result
  from public.students s
  left join public.profiles p on p.id=s.profile_id
  where s.id=p_student_id;

  if v_result is null then raise exception 'Student not found'; end if;
  perform public.write_audit('student_dossier_viewed','student',p_student_id::text,null,null,null);
  return v_result;
end
$function$;
REVOKE ALL ON FUNCTION public.admin_get_student_dossier(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_get_student_dossier(uuid) TO authenticated;
