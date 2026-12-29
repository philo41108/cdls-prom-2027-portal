export async function deleteAuthAndRecover({deleteAuthUser,restoreProfile,updateAudit,identity}) {
 let deleted;
 try { deleted=await deleteAuthUser(); }
 catch(error) { deleted={error:{message:error instanceof Error?error.message:String(error)}}; }
 if(!deleted?.error) {
  let auditError=null;
  try { const audit=await updateAudit({auth_deletion_pending:false,auth_deleted:true,profile_removed:true,...identity});auditError=audit?.error?.message||null; }
  catch(error) { auditError=error instanceof Error?error.message:String(error); }
  return {success:true,auditUpdateError:auditError};
 }
 let restored;
 try { restored=await restoreProfile(); }
 catch(error) { restored={error:{message:error instanceof Error?error.message:String(error)}}; }
 const restoreError=restored?.error||(!restored?.data?.id?{message:"Profile row was not returned after reactivation"}:null);
 let auditError=null;
 try {
  const audit=await updateAudit({
   auth_deletion_pending:false,auth_deleted:false,deletion_failed:true,
   auth_deletion_error:deleted.error.message,profile_restored:!restoreError,
   profile_retained:!restoreError,profile_removed:false,...identity
  });
  auditError=audit?.error?.message||null;
 } catch(error) { auditError=error instanceof Error?error.message:String(error); }
 return {
  success:false,
  error:restoreError?"Auth deletion failed and profile reactivation also failed":"Auth deletion failed; account was reactivated so it remains accessible and can be retried",
  detail:deleted.error.message,
  profileRestoreError:restoreError?.message||null,
  auditUpdateError:auditError
 };
}
