-- Student-scoped available credit. Uses the ledger's reversal-aware payment_unallocated_minor().
create or replace function public.student_available_credit()
returns bigint
language sql stable security definer set search_path = '' as $$
  select coalesce(sum(public.payment_unallocated_minor(pay.id)),0)::bigint
  from public.payments pay
  join public.students s on s.id=pay.student_id
  where s.profile_id=auth.uid() and pay.status='confirmed'
$$;
revoke all on function public.student_available_credit() from public,anon;
grant execute on function public.student_available_credit() to authenticated;
