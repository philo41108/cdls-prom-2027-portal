-- A committee member holding view_students could open the Students screen and see zero rows.
-- student_financial_directory is security_invoker and joins students to profiles. The students
-- policy allows has_permission('view_students'), but profiles only allowed the caller's own row,
-- manage_student_accounts or manage_committee_accounts, so the join dropped every row.
-- This adds the missing read: the profile of a student, for anyone who may view students.
create policy profiles_read_students_for_viewers on public.profiles
for select using (
  public.has_permission('view_students')
  and exists (select 1 from public.students s where s.profile_id = public.profiles.id)
);
