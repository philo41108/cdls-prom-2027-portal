-- A stuck approved reset request could not be cleared.
--
-- Defect: student deletion does not remove password reset requests, so an
-- approved request whose student is later deleted stays in the committee's
-- "Link already issued" box forever. No link can be generated for it (the
-- function refuses), and reject only applies to pending requests, so there was
-- no way to take the row off the page.
--
-- This adds one function that clears an approved request, with a reason in the
-- audit log. Pending requests keep using the existing reject path.

begin;

create or replace function public.admin_clear_student_password_reset_request(
  p_request_id uuid,
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path=''
as $function$
declare
  v_actor uuid := public.require_permission('manage_password_reset_requests');
  v_request public.student_password_reset_requests%rowtype;
begin
  if p_request_id is null then
    raise exception 'A reset request is required';
  end if;
  if p_reason is null or length(btrim(p_reason)) < 3 then
    raise exception 'A reason is required to clear a reset request';
  end if;

  select * into v_request
  from public.student_password_reset_requests
  where id=p_request_id
  for update;

  if not found then
    raise exception 'This reset request no longer exists';
  end if;
  if v_request.status<>'approved' then
    raise exception 'Only an approved request can be cleared here. Reject a pending request instead.';
  end if;

  perform public.write_audit(
    'student_password_reset_request_cleared',
    'student_password_reset_request',
    v_request.id::text,
    btrim(p_reason),
    jsonb_build_object(
      'typed_email',v_request.typed_email,
      'typed_name',v_request.typed_name,
      'requested_at',v_request.requested_at,
      'resolved_student_id',v_request.resolved_student_id,
      'reset_link_generated_at',v_request.reset_link_generated_at,
      'status',v_request.status
    ),
    jsonb_build_object('status','cleared'),
    null,
    jsonb_build_object('source','committee_password_reset_page')
  );

  delete from public.student_password_reset_requests where id=v_request.id;

  return jsonb_build_object('success',true,'cleared_request_id',v_request.id);
end
$function$;

revoke all on function public.admin_clear_student_password_reset_request(uuid,text) from public, anon;
grant execute on function public.admin_clear_student_password_reset_request(uuid,text) to authenticated;

commit;
