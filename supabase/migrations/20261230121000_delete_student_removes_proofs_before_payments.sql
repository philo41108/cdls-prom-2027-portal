-- A student with an approved payment proof could not be deleted.
-- admin_begin_student_deletion detached the proof from its payment first
-- (set resulting_payment_id = null) while the proof stayed 'approved', which
-- violates proof_review_fields_consistent: an approved proof must point at the
-- payment it created. The constraint is right; the writer was wrong.
-- The function already deletes every proof of the student later in the same
-- transaction, so the detach is removed and the proofs are deleted before the
-- payments they point at, which also satisfies the ON DELETE RESTRICT foreign key.
do $mig$
declare d text; d2 text;
begin
  d := pg_get_functiondef('public.admin_begin_student_deletion'::regproc);
  if position('update public.payment_proofs set resulting_payment_id=null' in d) = 0 then
    raise exception 'expected detach statement not found in admin_begin_student_deletion';
  end if;
  d2 := regexp_replace(d, 'update public\.payment_proofs set resulting_payment_id=null[^;]*;', 'delete from public.payment_proofs where student_id=p_student_id;', 'i');
  if d2 = d then raise exception 'replace did nothing'; end if;
  execute d2 || chr(59);
end
$mig$;
