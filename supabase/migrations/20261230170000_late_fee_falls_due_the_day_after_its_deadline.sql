-- 20261230170000_late_fee_falls_due_the_day_after_its_deadline.sql
--
-- Defect: a late fee's due date was copied from its parent obligation's due date
-- at the moment the fee was created, and nothing moved it afterwards. When the
-- parent's deadline later moved - a round edit, a global deadline extension, or a
-- manual due-date change - the fee kept the date it was born with. The database
-- today holds three fees all due 2026-10-01: one belongs to a deposit due
-- 2026-12-29 and two to deposits due 2027-01-15.
--
-- This is not only a display problem. Payments and student credit are allocated
-- oldest-first by due date (public.allocate_payment_oldest_first_internal and
-- public.allocate_student_credit_oldest_first_internal), so a fee dated in the
-- past takes a student's money ahead of the deposit the fee belongs to.
--
-- The rule: a late fee falls due the day after the deadline it relates to. That
-- is a statement about the relationship, not about the moment of creation, so it
-- holds on insert and on every later move of the parent's deadline, and it holds
-- whether or not the fee already carries money. A fee dated to a deadline that no
-- longer exists is wrong in both directions.
--
-- What this migration does:
--   1. BEFORE INSERT on public.obligations: a late fee's due date is the parent's
--      due date plus one day, from whatever path creates it. It lives in a
--      trigger rather than inside the reconciliation function so a second
--      creation path added later cannot quietly break the rule. It is named to
--      fire before obligations_auto_allocate_student_credit, so credit allocation
--      sees the corrected date on the same insert.
--   2. AFTER UPDATE OF due_at on public.obligations: when a parent's deadline
--      moves, its late-fee children move with it, to one day after. Again a
--      trigger rather than patching each function that can move a date.
--   3. A backfill of existing fee rows, but only where the parent still exists and
--      the fee has no money allocated to it. A fee that already holds an
--      allocation is left where it is: moving its date would move money, and that
--      is a separate decision from repairing a stale date.
--   4. Each change is written to the audit log with the old and new date.
--
-- Existing data: the backfill changes due_at only. No row is inserted or deleted,
-- and no allocation is touched.
--
-- Live count at the time of writing: 3 late fees, 3 with a live parent, 0 with an
-- allocation, 3 to correct, 0 already correct.

do $guard$
begin
  if not exists(
    select 1 from information_schema.columns
    where table_schema='public' and table_name='obligations' and column_name='parent_obligation_id'
  ) then
    raise exception 'public.obligations.parent_obligation_id is missing: this migration is written for the current schema';
  end if;
  if exists(
    select 1 from pg_trigger
    where tgrelid='public.obligations'::regclass and tgname='obligations_before_late_fee_due_date'
  ) then
    raise exception 'obligations_before_late_fee_due_date already exists: this migration has been applied';
  end if;
end $guard$;

create or replace function private.set_late_fee_due_date()
 returns trigger
 language plpgsql
 security definer
 set search_path TO ''
as $function$
declare
  v_parent_due date;
begin
  if new.obligation_type='late_fee' and new.parent_obligation_id is not null then
    select o.due_at into v_parent_due
    from public.obligations o
    where o.id=new.parent_obligation_id;

    if v_parent_due is not null then
      new.due_at := v_parent_due + 1;
    end if;
  end if;

  return new;
end
$function$;

create or replace function private.carry_late_fee_due_dates()
 returns trigger
 language plpgsql
 security definer
 set search_path TO ''
as $function$
declare
  r record;
begin
  if new.due_at is distinct from old.due_at and new.due_at is not null and pg_trigger_depth() < 4 then
    for r in
      select c.id, c.due_at as old_due, new.due_at + 1 as new_due
      from public.obligations c
      where c.parent_obligation_id=new.id
        and c.obligation_type='late_fee'
        and c.due_at is distinct from new.due_at + 1
      order by c.id
    loop
      update public.obligations set due_at=r.new_due where id=r.id;

      perform public.write_audit(
        'late_fee_due_date_followed_deadline','obligation',r.id::text,
        'Parent deadline moved, so the late fee moved with it to the day after',
        jsonb_build_object('due_at',r.old_due,'parent_due_at',old.due_at),
        jsonb_build_object('due_at',r.new_due,'parent_due_at',new.due_at)
      );
    end loop;
  end if;

  return null;
end
$function$;

revoke all on function private.set_late_fee_due_date() from public, anon, authenticated;
revoke all on function private.carry_late_fee_due_dates() from public, anon, authenticated;

drop trigger if exists obligations_before_late_fee_due_date on public.obligations;
create trigger obligations_before_late_fee_due_date
  before insert on public.obligations
  for each row execute function private.set_late_fee_due_date();

drop trigger if exists obligations_after_due_date_carries_late_fees on public.obligations;
create trigger obligations_after_due_date_carries_late_fees
  after update of due_at on public.obligations
  for each row execute function private.carry_late_fee_due_dates();

do $backfill$
declare
  r record;
  v_fixed integer := 0;
begin
  for r in
    select f.id, f.due_at as old_due, par.due_at + 1 as new_due
    from public.obligations f
    join public.obligations par on par.id=f.parent_obligation_id
    where f.obligation_type='late_fee'
      and par.due_at is not null
      and f.due_at is distinct from par.due_at + 1
      and not exists (
        select 1 from public.payment_allocations a where a.obligation_id=f.id
      )
    order by f.created_at, f.id
  loop
    update public.obligations set due_at=r.new_due where id=r.id;

    perform public.write_audit(
      'late_fee_due_date_corrected','obligation',r.id::text,
      'Late fee due date set to the day after the deadline it relates to',
      jsonb_build_object('due_at',r.old_due),
      jsonb_build_object('due_at',r.new_due)
    );

    v_fixed := v_fixed + 1;
  end loop;

  raise notice 'late fee due dates corrected: %', v_fixed;
end $backfill$;
