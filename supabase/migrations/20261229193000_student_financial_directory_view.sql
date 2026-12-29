-- Committee directory summary: one grouped view, shared financial source for every row.
-- Net paid includes confirmed payments and reversal rows. Outstanding sums the
-- canonical per-obligation remainder, including instalments, fees and adjustments.
create or replace view public.student_financial_directory
with (security_invoker = true)
as
select
 s.id as student_id,
 p.full_name,
 p.email,
 s.student_number,
 s.is_active,
 p.is_active as profile_active,
 coalesce(pay.net_paid_minor,0)::bigint as net_paid_minor,
 coalesce(obl.outstanding_minor,0)::bigint as outstanding_minor,
 coalesce(obl.obligation_count,0)>0 as has_obligations
from public.students s
join public.profiles p on p.id=s.profile_id
left join lateral (
 select sum(pm.amount_minor)::bigint as net_paid_minor
 from public.payments pm
 where pm.student_id=s.id
   and pm.status::text in ('confirmed','reversal')
) pay on true
left join lateral (
 select
  count(*)::bigint as obligation_count,
  sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
 from public.obligations o
 where o.student_id=s.id
) obl on true;

grant select on public.student_financial_directory to authenticated;
