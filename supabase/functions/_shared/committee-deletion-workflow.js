export async function deleteAuthAndRecover({deleteAuthUser,restoreProfile,updateAudit,identity}) {
 const deleted=await deleteAuthUser();
 if(!deleted?.error) {
  const audit=await updateAudit({auth_deletion_pending:false,auth_deleted:true,profile_removed:true,...identity});
  return {success:true,auditUpdateError:audit?.error?.message||null};
 }
 const restored=await restoreProfile();
 const restoreError=restored?.error||null;
 const audit=await updateAudit({
  auth_deletion_pending:false,auth_deleted:false,deletion_failed:true,
  auth_deletion_error:deleted.error.message,profile_restored:!restoreError,
  profile_retained:!restoreError,profile_removed:false,...identity
 });
 return {
  success:false,
  error:restoreError?"Auth deletion failed and profile reactivation also failed":"Auth deletion failed; account was reactivated so it remains accessible and can be retried",
  detail:deleted.error.message,
  profileRestoreError:restoreError?.message||null,
  auditUpdateError:audit?.error?.message||null
 };
}
