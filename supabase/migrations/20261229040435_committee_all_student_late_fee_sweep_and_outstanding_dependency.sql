-- Complete the automatic late-fee dependency and committee-read sweep.
-- admin_student_directory is the committee's all-student read entry point.
-- Its ledger call reconciles every student before the directory is returned.
-- Committee members hold view_financial_records.
-- The fee rule remains read-time; this does not introduce a scheduler or button.

CREATE OR REPLACE FUNCTION public.obligation_outstanding_minor(p_obligation_id uuid)
 RETURNS bigint
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select greatest(
    o.amount_minor
    - coalesce((
        select sum(greatest(
          0,
          w.amount_minor - coalesce((
            select sum(r.amount_minor)
            from public.obligation_waiver_reinstatements r
            where r.waiver_id=w.id
          ),0)
        ))
        from public.obligation_waivers w
        where w.obligation_id=o.id
      ),0)
    - coalesce((
        select sum(a.amount_minor)
        from public.payment_allocations a
        where a.obligation_id=o.id
      ),0),
    0
  )::bigint
  from public.obligations o
  where o.id=p_obligation_id
$function$;

CREATE OR REPLACE FUNCTION public.admin_student_directory()
 RETURNS TABLE(
   student_id uuid,
   profile_id uuid,
   full_name text,
   email text,
   student_number text,
   package_fee_minor bigint,
   is_active boolean,
   profile_active boolean
 )
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform public.require_permission('view_students');
  if public.has_permission('view_financial_records') then
    perform count(*) from public.get_student_money_ledger(null);
  end if;
  return query
    select s.id,s.profile_id,p.full_name,p.email,s.student_number,
           s.package_fee_minor,s.is_active,coalesce(p.is_active,false)
    from public.students s
    left join public.profiles p on p.id=s.profile_id
    order by p.full_name nulls last,s.student_number;
end
$function$;
