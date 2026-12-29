-- Restore file for the two legacy same-payment amount-edit rows targeted by
-- 20261229173000_edit_extra_charge_allocation_in_place.sql.
-- Production snapshot: 2026-12-29. Student: Test 4.
--
-- IMPORTANT: this file restores the pre-cleanup allocation state, not merely
-- the two deleted child rows. The cleanup folds each -5000 child into its
-- original allocation by changing the original amount. Restoring only the
-- child rows would double-subtract 5000 from each allocation.
--
-- Correct restore prerequisites:
-- 1. Confirm both child IDs are absent.
-- 2. Confirm both original allocation IDs still exist with folded amounts
--    (20000 and 5000 minor units respectively).
-- 3. In the same transaction, restore original amounts to 25000 and 10000,
--    then reinsert the two child rows below.
-- 4. Abort if the expected current base amounts do not match. Investigate any
--    intervening payment/allocation activity instead of forcing this restore.
--
-- Manual recovery artifact only. Do not run blindly or after later edits or
-- payment reversals.

begin;

do $restore$
begin
  if exists (
    select 1 from public.payment_allocations
    where id in (
      'd8a7bc45-e50b-4fc0-a506-13ba99dcf9b2',
      'e7a7615c-688e-410b-81d4-198120716ef6'
    )
  ) then
    raise exception 'Restore aborted: one or more legacy child rows already exist';
  end if;

  if (select count(*) from public.payment_allocations
      where (id='d68d522f-4db5-438b-b38d-751a6f58c207' and amount_minor=20000)
         or (id='0817e1df-dab9-4303-9532-7674149f1899' and amount_minor=5000)) <> 2 then
    raise exception 'Restore aborted: original allocation rows are missing or have unexpected amounts';
  end if;
end
$restore$;

update public.payment_allocations
set amount_minor=25000
where id='d68d522f-4db5-438b-b38d-751a6f58c207'
  and amount_minor=20000;

update public.payment_allocations
set amount_minor=10000
where id='0817e1df-dab9-4303-9532-7674149f1899'
  and amount_minor=5000;

insert into public.payment_allocations
  (id, payment_id, obligation_id, amount_minor, reverses_allocation_id, created_at)
values
  ('d8a7bc45-e50b-4fc0-a506-13ba99dcf9b2',
   'ebef3822-1836-4003-b7d5-e2a2a2ea1645',
   'aea9ebc9-f42b-4828-9074-a9f0784ed13a',
   -5000,
   'd68d522f-4db5-438b-b38d-751a6f58c207',
   '2026-12-29 16:58:09.827603+00'),
  ('e7a7615c-688e-410b-81d4-198120716ef6',
   'ebef3822-1836-4003-b7d5-e2a2a2ea1645',
   'aea9ebc9-f42b-4828-9074-a9f0784ed13a',
   -5000,
   '0817e1df-dab9-4303-9532-7674149f1899',
   '2026-12-29 16:58:38.617601+00');

commit;
