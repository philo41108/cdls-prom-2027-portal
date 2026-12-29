import { createClient } from "npm:@supabase/supabase-js@2.121.0";
const corsHeaders={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers:{...corsHeaders,"Content-Type":"application/json"}});
Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:corsHeaders});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 const authorization=req.headers.get("Authorization")??"",token=authorization.startsWith("Bearer ")?authorization.slice(7):"";
 if(!token)return json({error:"Authentication required"},401);
 const url=Deno.env.get("SUPABASE_URL"),serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),anonKey=Deno.env.get("SUPABASE_ANON_KEY");
 if(!url||!serviceKey||!anonKey)return json({error:"Server configuration is incomplete"},500);
 const admin=createClient(url,serviceKey,{auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
 const caller=createClient(url,anonKey,{global:{headers:{Authorization:\`Bearer \${token}\`}},auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
 const {data:authData,error:authError}=await admin.auth.getUser(token);
 if(authError||!authData.user)return json({error:"Invalid session"},401);
 const actorId=authData.user.id;
 const {data:actor,error:actorError}=await admin.from("profiles").select("id,role,is_active,must_change_password").eq("id",actorId).maybeSingle();
 if(actorError||!actor||actor.role!=="super_admin"||!actor.is_active||actor.must_change_password)return json({error:"Only an active Super Admin can delete committee accounts"},403);
 let body:{user_id?:unknown;confirm_name?:unknown};
 try{body=await req.json();}catch{return json({error:"Invalid JSON body"},400);}
 if(typeof body.user_id!=="string"||typeof body.confirm_name!=="string")return json({error:"user_id and confirm_name are required"},400);
 const {data:job,error:jobError}=await caller.rpc("admin_begin_committee_account_deletion",{p_user_id:body.user_id,p_confirm_name:body.confirm_name});
 if(jobError||!job?.success)return json({error:jobError?.message||"Could not begin committee account deletion"},400);
 const {error:deleteError}=await admin.auth.admin.deleteUser(job.auth_user_id);
 if(deleteError){
  const {error:restoreError}=await admin.from("profiles").update({is_active:true,updated_at:new Date().toISOString()}).eq("id",job.auth_user_id);
  const {error:auditError}=await admin.from("audit_logs").update({metadata:{auth_deletion_pending:false,auth_deleted:false,deletion_failed:true,auth_deletion_error:deleteError.message,profile_restored:!restoreError,full_name:job.full_name,email:job.email}}).eq("id",job.audit_id);
  return json({error:restoreError?"Auth deletion failed and profile reactivation also failed":"Auth deletion failed; account was reactivated so it remains accessible and can be retried",audit_id:job.audit_id,detail:deleteError.message,audit_update_error:auditError?.message,profile_restore_error:restoreError?.message},500);
 }
 const {error:auditError}=await admin.from("audit_logs").update({metadata:{auth_deletion_pending:false,auth_deleted:true,full_name:job.full_name,email:job.email}}).eq("id",job.audit_id);
 return json({success:true,audit_id:job.audit_id,profile_retained:true,audit_update_warning:auditError?.message||null});
});