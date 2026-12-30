-- Item 9: deadlines, the grace date and payment dates use the Cairo date, not UTC.
--
-- Before: every comparison and default used current_date, which is the database
-- session timezone (UTC on Supabase). A deadline of 1 December therefore ended at
-- 00:00 UTC on 2 December, which is 02:00 in Cairo (03:00 in summer). Two things
-- followed: the fee was assessed two to three hours after Cairo midnight, and a
-- payment recorded between 00:00 and 02:00 Cairo on the day after the deadline got
-- payment_date = current_date = the deadline day, so it counted as on time and
-- suppressed the fee. The ledger also treated a payment dated D as if it happened
-- at 00:00 UTC, which is 02:00 Cairo.
--
-- After: one helper, public.cairo_today(), returns the date in Africa/Cairo, and
-- every deadline, grace-date and payment-date comparison or stamp uses it:
--   private.reconcile_student_late_fees   (grace test, overdue test)
--   record_confirmed_payment              (payment_date default and audit)
--   approve_payment_proof                 (payment_date default)
--   reverse_confirmed_payment             (reversal payment date)
-- The payments.payment_date column default becomes the Cairo date too, and the
-- ledger stamps a payment dated D at Cairo midnight instead of UTC midnight.
--
-- Run this after item 7. It is idempotent: each function is skipped if it already
-- calls cairo_today(), and the ledger cast is skipped if it already names Cairo.
--
-- Data impact on existing rows: no stored value changes and nothing is repriced.
-- The only visible difference is the ledger's timestamp for payment entries, which
-- moves from 02:00 Cairo to 00:00 Cairo on the same date, so same-day ordering
-- against obligations is corrected. Deadlines already stamped keep their date.

create or replace function public.cairo_today()
returns date
language sql
stable
set search_path = ''
as $function$
  select (now() at time zone 'Africa/Cairo')::date
$function$;

revoke all on function public.cairo_today() from public, anon, authenticated;

do $mig$
declare
  sig text;
  d text;
  d2 text;
begin
  foreach sig in array array[
    'public.record_confirmed_payment(uuid,bigint,public.payment_method,date,text,text)',
    'public.approve_payment_proof(uuid,public.payment_method,date,text,text,bigint)',
    'public.approve_payment_proof(uuid,public.payment_method,date,text,text)',
    'public.reverse_confirmed_payment(uuid,text)',
    'private.reconcile_student_late_fees(uuid)'
  ]
  loop
    if to_regprocedure(sig) is null then
      continue;
    end if;

    d := pg_get_functiondef(sig::regprocedure);

    if position('cairo_today' in d) > 0 then
      continue;
    end if;

    d2 := regexp_replace(d, 'current_date', 'public.cairo_today()', 'gi');

    if d2 <> d then
      execute d2;
    end if;
  end loop;

  if to_regprocedure('public.get_student_money_ledger(uuid)') is not null then
    d := pg_get_functiondef('public.get_student_money_ledger(uuid)'::regprocedure);

    if position('at time zone ''Africa/Cairo''' in d) = 0 then
      d2 := regexp_replace(
        d,
        'p\.payment_date::timestamp with time zone',
        '(p.payment_date::timestamp at time zone ''Africa/Cairo'')',
        'i'
      );

      if d2 = d then
        raise exception 'get_student_money_ledger: payment_date cast not found, nothing changed';
      end if;

      execute d2;
    end if;
  end if;
end
$mig$;

alter table public.payments
  alter column payment_date set default ((now() at time zone 'Africa/Cairo')::date);
