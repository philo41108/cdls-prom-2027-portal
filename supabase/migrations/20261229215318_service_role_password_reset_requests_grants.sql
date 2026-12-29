-- service_role is the identity the admin-reset-student-password edge function
-- uses to read and update reset requests. Without these grants the function
-- fails with 42501 permission denied even though it bypasses row-level security.
grant select, update on table public.student_password_reset_requests to service_role;
