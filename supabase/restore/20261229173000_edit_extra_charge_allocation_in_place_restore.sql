-- Restore file for the two legacy same-payment amount-edit rows targeted by
-- 20261229173000_edit_extra_charge_allocation_in_place.sql.
-- Snapshot queried from production on 2026-12-29. Student: Test 4.
-- This file is a recovery artifact only; do not run unless restoring these rows
-- after confirming their absence and restoring the matching source allocation state.
begin;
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
