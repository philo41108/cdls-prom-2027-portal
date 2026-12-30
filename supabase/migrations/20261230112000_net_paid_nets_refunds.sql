-- Net paid now nets refunds as well as reversals.
do $mig$
declare d text; d2 text;
begin
  d := pg_get_functiondef('public.admin_export_financial_data'::regproc);
  d2 := replace(d,
    'coalesce(sum(pay.amount_minor) filter(where pay.status::text in (''confirmed'',''reversal'')),0)::bigint as net_paid_minor',
    '(coalesce(sum(pay.amount_minor) filter(where pay.status::text in (''confirmed'',''reversal'')),0)-coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0))::bigint as net_paid_minor');
  if d2 = d then raise exception 'net_paid expression not found'; end if;
  d := d2;
  d2 := replace(d,
    '''net_paid_minor'',coalesce(pay.net_paid_minor,0),',
    '''net_paid_minor'',coalesce(pay.net_paid_minor,0),''net_collected_minor'',coalesce(pay.net_paid_minor,0),');
  if d2 = d then raise exception 'student_totals net_paid key not found'; end if;
  execute d2 || chr(59);
end
$mig$;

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
 coalesce(obl.obligation_count,0)>0 as has_obligations,
 s.package_fee_minor
from public.students s
join public.profiles p on p.id=s.profile_id
left join lateral (
 select (coalesce(sum(pm.amount_minor) filter (where pm.status::text in ('confirmed','reversal')),0)
   - coalesce((select sum(r.amount_minor) from public.payment_refunds r where r.student_id=s.id),0))::bigint as net_paid_minor
 from public.payments pm
 where pm.student_id=s.id
) pay on true
left join lateral (
 select
  count(*)::bigint as obligation_count,
  sum(public.obligation_outstanding_minor(o.id))::bigint as outstanding_minor
 from public.obligations o
 where o.student_id=s.id
) obl on true;