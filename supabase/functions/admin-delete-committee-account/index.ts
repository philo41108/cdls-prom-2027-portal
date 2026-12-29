import { createClient } from "npm:@supabase/supabase-js@2.121.0";
import { deleteAuthAndRecover } from "../_shared/committee-deletion-workflow.js";
const allowedOrigins=new Set(["https://cdls-prom-2027-portal.pages.dev","https://cdls-prom-2027-portal-live.vercel.app"]);
const corsHeadersFor=(origin:string|null)=>({...(origin&&allowedOrigins.has(origin)?{"Access-Control-Allow-Origin":origin}:{}),"Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS","Vary":"Origin"});
Deno.serve(async(req:Request)=>{
 const origin=req.headers.get("Origin");
 const corsHeaders=corsHeadersFor(origin);
 const json=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers:{...corsHeaders,"Content-Type":"application/json"}});
 if(origin&&!allowedOrigins.has(origin))return json({error:"Origin not allowed"},403);
 if(req.method==="OPTIONS")return new Response("ok",{headers:corsHeaders});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 const authorization=req.headers.get("Authorization")??"",token=authorization.startsWith("Bearer ")?authorization.slice(7):"";
 if(!token)return json({error:"Authentication required"},401);
 const url=Deno.env.get("SUPABASE_URL"),serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),anonKey=Deno.env.get("SUPABASE_ANON_KEY");
 if(!url||!serviceKey||!anonKey)return json({error:"Server configuration is incomplete"},500);
 const admin=createClient(url,serviceKey,{auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
 const caller=createClient(url,anonKey,{global:{headers:{Authorization:`Bearer ${token}`}},auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
 const {data:authData,error:authError}=await admin.auth.getUser(token);
 if(authError||!authData.user)return json({error:"Invalid session"},401);
 const actorId=authData.user.id;
 const {data:actor,error:actorError}=await admin.from("profiles").select("id,role,is_active,must_change_password").eq("id",actorId).maybeSingle();
 if(actorError||!actor||actor.role!=="super_admin"||!actor.is_active||actor.must_change_password)return json({error:"Only an active Super Admin can delete committee accounts"},403);
 let body:{user_id?:unknown;confirm_name?:unknown;reason?:unknown};
 try{body=await req.json();}catch{return json({error:"Invalid JSON body"},400);}
 if(typeof body.user_id!=="string"||typeof body.confirm_name!=="string"||typeof body.reason!=="string"||!body.reason.trim())return json({error:"user_id, confirm_name and reason are required"},400);
 const {data:job,error:jobError}=await caller.rpc("admin_begin_committee_account_deletion",{p_user_id:body.user_id,p_confirm_name:body.confirm_name,p_reason:body.reason.trim()});
 if(jobError||!job?.success)return json({error:jobError?.message||"Could not begin committee account deletion"},400);
 const result=await deleteAuthAndRecover({
  deleteAuthUser:()=>admin.auth.admin.deleteUser(job.auth_user_id),
  restoreProfile:()=>admin.from("profiles").update({is_active:true,updated_at:new Date().toISOString()}).eq("id",job.auth_user_id).select("id").maybeSingle(),
  updateAudit:(metadata)=>admin.from("audit_logs").update({action_key:metadata.auth_deleted?"committee_account_deleted":"committee_account_deletion_failed",metadata}).eq("id",job.audit_id),
  identity:{full_name:job.full_name,email:job.email}
 });
 if(!result.success)return json({error:result.error,audit_id:job.audit_id,detail:result.detail,profile_restore_error:result.profileRestoreError,audit_update_error:result.auditUpdateError},500);
 return json({success:true,audit_id:job.audit_id,profile_retained:false,profile_removed:true,audit_update_warning:result.auditUpdateError||null});
});
