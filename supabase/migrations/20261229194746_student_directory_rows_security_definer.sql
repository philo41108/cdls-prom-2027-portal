create or replace function public.student_directory_rows()
returns table (
  student_id uuid, full_name text, email text, student_number text,
  is_active boolean, profile_active boolean, net_paid_minor bigint,
  outstanding_minor bigint, has_obligations boolean, package_fee_minor bigint
)
language plpgsql security definer set search_path = public
as $$
begin
  if not public.has_permission('view_students') then
    return;
  end if;
  return query
  select s.id, p.full_name, p.email, s.student_number, s.is_active, p.is_active,
    coalesce(pay.net_paid_minor,0)::bigint,
    coalesce(obl.outstanding_minor,0)::bigint,
    coalesce(obl.obligation_count,0) > 0,
    s.package_fee_minor
  from public.students s
  join public.profiles p on p.id = s.profile_id
  left join lateral (
    select sum(pm.amount_minor)::bigint as net_paid_minor
    from public.payments pm
    where pm.student_id = s.id and pm.status::text in ('confirmed','reversal')
  ) pay on true
  left join lateral (
    select count(*)::bigint as obligation_count,
           sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
    from public.obligations o
    where o.student_id = s.id
  ) obl on true;
end;
$$;

grant execute on function public.student_directory_rows() to authenticated;

create or replace view public.student_financial_directory
with (security_invoker = true)
as select * from public.student_directory_rows();

grant select on public.student_financial_directory to authenticated;
