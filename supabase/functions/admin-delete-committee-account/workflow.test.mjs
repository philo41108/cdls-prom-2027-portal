import test from "node:test";
import assert from "node:assert/strict";
import { deleteAuthAndRecover } from "../_shared/committee-deletion-workflow.js";

test("Auth deletion failure reactivates the profile and records the recovery", async()=>{
 const state={active:false,audit:null,deleteCalls:0,restoreCalls:0};
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>{state.deleteCalls++;return {error:{message:"simulated Auth API outage"}};},
  restoreProfile:async()=>{state.restoreCalls++;state.active=true;return {error:null};},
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
 assert.equal(state.audit.full_name,"Committee Test");
 assert.equal(state.audit.email,"committee@example.test");
});

test("successful Auth deletion retains the profile and finalizes the audit", async()=>{
 let audit;
 const result=await deleteAuthAndRecover({
  deleteAuthUser:async()=>({error:null}),
  restoreProfile:async()=>{throw new Error("must not restore on success");},
  updateAudit:async metadata=>{audit=metadata;return {error:null};},
  identity:{full_name:"Committee Test",email:"committee@example.test"}
 });
 assert.equal(result.success,true);
 assert.equal(audit.auth_deleted,true);
 assert.equal(audit.profile_retained,true);
});
