create table if not exists public.payment_refunds (
 id uuid primary key default gen_random_uuid(),
 payment_id uuid not null references public.payments(id) on delete restrict,
 student_id uuid not null references public.students(id) on delete restrict,
 amount_minor bigint not null check (amount_minor>0),
 reason text not null check (length(trim(reason))>0),
 recorded_by uuid references public.profiles(id) on delete set null,
 recorded_by_name text not null,
 created_at timestamptz not null default now()
);
create index if not exists payment_refunds_student_created_idx on public.payment_refunds(student_id,created_at desc);
create index if not exists payment_refunds_payment_idx on public.payment_refunds(payment_id);
alter table public.payment_refunds enable row level security;
create policy payment_refunds_student_read on public.payment_refunds
 for select to authenticated using (
   exists(select 1 from public.students s where s.id=student_id and s.profile_id=auth.uid())
 );
create policy payment_refunds_committee_read on public.payment_refunds
 for select to authenticated using (public.has_permission('view_financial_records'));
revoke all on public.payment_refunds from anon,authenticated;
grant select on public.payment_refunds to authenticated;

create or replace function public.record_payment_refund(
 p_payment_id uuid,p_amount_minor bigint,p_reason text
) returns uuid
language plpgsql security definer set search_path=''
as $$
declare
 v_actor uuid:=public.require_permission('reverse_payments');
 v_payment public.payments%rowtype;
 v_refunded bigint;
 v_refund_id uuid;
begin
 if p_amount_minor is null or p_amount_minor<=0 then raise exception 'Refund amount must be positive'; end if;
 if p_reason is null or length(trim(p_reason))=0 then raise exception 'Refund reason required'; end if;
 select * into v_payment from public.payments where id=p_payment_id for update;
 if not found or v_payment.status<>'confirmed' or v_payment.reverses_payment_id is not null then
   raise exception 'Confirmed original payment not found';
 end if;
 if exists(select 1 from public.payments r where r.reverses_payment_id=v_payment.id) then
   raise exception 'A reversed payment cannot be refunded';
 end if;
 select coalesce(sum(amount_minor),0) into v_refunded
 from public.payment_refunds where payment_id=v_payment.id;
 if p_amount_minor>v_payment.amount_minor-v_refunded then
   raise exception 'Refund exceeds remaining refundable amount';
 end if;
 insert into public.payment_refunds(payment_id,student_id,amount_minor,reason,recorded_by,recorded_by_name)
 select v_payment.id,v_payment.student_id,p_amount_minor,trim(p_reason),v_actor,p.full_name
 from public.profiles p where p.id=v_actor
 returning id into v_refund_id;
 perform public.write_audit(
  'payment_refund_recorded','payment_refund',v_refund_id::text,trim(p_reason),null,
  jsonb_build_object('payment_id',v_payment.id,'student_id',v_payment.student_id,
   'amount_minor',p_amount_minor,'recorded_by',v_actor,'created_at',now())
 );
 return v_refund_id;
end $$;
revoke all on function public.record_payment_refund(uuid,bigint,text) from public,anon;
grant execute on function public.record_payment_refund(uuid,bigint,text) to authenticated;


-- A refunded payment cannot later be reversed as if the refunded amount were still held.
-- The refund RPC and reversal flow both lock the original payment row, serializing this check.
create or replace function public.prevent_reversal_of_refunded_payment()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
 if new.reverses_payment_id is not null and exists(
   select 1 from public.payment_refunds r where r.payment_id=new.reverses_payment_id
 ) then
   raise exception 'Payment has recorded refunds and cannot be reversed';
 end if;
 return new;
end $$;
drop trigger if exists payment_refunds_block_reversal on public.payments;
create trigger payment_refunds_block_reversal
before insert on public.payments
for each row execute function public.prevent_reversal_of_refunded_payment();
revoke all on function public.prevent_reversal_of_refunded_payment() from public,anon,authenticated;
