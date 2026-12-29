import test from "node:test";
import assert from "node:assert/strict";
import { deleteAuthAndRecover } from "../_shared/committee-deletion-workflow.js";

test("Auth deletion failure reactivates the profile and records the recovery", async()=>{
 const state={active:false,audit:null,deleteCalls:0,restoreCalls:0};
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>{state.deleteCalls++;return {error:{message:"simulated Auth API outage"}};},
  restoreProfile:async()=>{state.restoreCalls++;state.active=true;return {data:{id:"target-profile"},error:null};},
  updateAudit:async metadata=>{state.audit=metadata;return {error:null};},
  identity:{full_name:"Committee Test",email:"committee@example.test"}
 });
 assert.equal(state.deleteCalls,1);
 assert.equal(state.restoreCalls,1);
 assert.equal(state.active,true,"profile must be reactivated");
 assert.equal(result.success,false);
 assert.equal(state.audit.auth_deleted,false);
 assert.equal(state.audit.deletion_failed,true);
 assert.equal(state.audit.profile_restored,true);
 assert.equal(state.audit.profile_retained,true);
 assert.equal(state.audit.profile_removed,false);
 assert.equal(state.audit.full_name,"Committee Test");
 assert.equal(state.audit.email,"committee@example.test");
});

test("thrown Auth transport failure also triggers profile restoration", async()=>{
 let restored=false;
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>{throw new Error("network unavailable");},
  restoreProfile:async()=>{restored=true;return {data:{id:"target-profile"},error:null};},
  updateAudit:async()=>({error:null}),
  identity:{full_name:"Committee Test",email:"committee@example.test"}
 });
 assert.equal(restored,true);
 assert.equal(result.success,false);
 assert.equal(result.detail,"network unavailable");
 assert.equal(result.profileRestoreError,null);
});

test("profile restoration failure is surfaced rather than reported as recovered", async()=>{
 let audit;
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>({error:{message:"simulated Auth API outage"}}),
  restoreProfile:async()=>({data:null,error:{message:"database unavailable"}}),
  updateAudit:async metadata=>{audit=metadata;return {error:null};},
  identity:{full_name:"Committee Test",email:"committee@example.test"}
 });
 assert.equal(result.success,false);
 assert.match(result.error,/reactivation also failed/);
 assert.equal(audit.profile_restored,false);
 assert.equal(audit.profile_retained,false);
});

test("successful Auth deletion removes the linked profile and finalizes audit", async()=>{
 let audit;
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>({error:null}),
  restoreProfile:async()=>{throw new Error("must not restore on success");},
  updateAudit:async metadata=>{audit=metadata;return {error:null};},
  identity:{full_name:"Committee Test",email:"committee@example.test"}
 });
 assert.equal(result.success,true);
 assert.equal(audit.auth_deleted,true);
 assert.equal(audit.profile_removed,true);
});
