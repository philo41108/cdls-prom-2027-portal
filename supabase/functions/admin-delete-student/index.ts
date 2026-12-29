import { createClient } from "npm:@supabase/supabase-js@2.121.0";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });

type Cleanup = { status?: string; storage_remaining?: Array<{bucket:string;path:string}>; auth_user_id?: string; auth_pending?: boolean; last_error?: string|null };

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const authorization=req.headers.get("Authorization")??"";
  const token=authorization.startsWith("Bearer ")?authorization.slice(7):"";
  if(!token)return json({error:"Authentication required"},401);
  const url=Deno.env.get("SUPABASE_URL"), serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"), anonKey=Deno.env.get("SUPABASE_ANON_KEY");
  if(!url||!serviceKey||!anonKey)return json({error:"Server configuration is incomplete"},500);
  const admin=createClient(url,serviceKey,{auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
  const caller=createClient(url,anonKey,{global:{headers:{Authorization:`Bearer ${token}`}},auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});
  const {data:authData,error:authError}=await admin.auth.getUser(token);
  if(authError||!authData.user)return json({error:"Invalid session"},401);
  const actorId=authData.user.id;
  const {data:actor,error:actorError}=await admin.from("profiles").select("id,role,is_active,must_change_password").eq("id",actorId).maybeSingle();
  if(actorError||!actor||!actor.is_active||actor.must_change_password)return json({error:"An active account with a completed password change is required"},403);
  const {data:allowed,error:permissionError}=await caller.rpc("has_permission",{required_permission:"delete_students"});
  if(permissionError||allowed!==true)return json({error:"You do not have permission to permanently delete a student"},403);

  let body:{student_id?:unknown;audit_id?:unknown;confirm_name?:unknown};
  try{body=await req.json();}catch{return json({error:"Invalid JSON body"},400);}

  let auditId:number, cleanup:Cleanup, studentName:string, authUserId:string;
  if(typeof body.audit_id==="number"){
    auditId=body.audit_id;
    const {data:log,error}=await admin.from("audit_logs").select("id,metadata,before_data,action_key").eq("id",auditId).eq("action_key","student_permanently_deleted").maybeSingle();
    if(error||!log)return json({error:"Deletion job not found",detail:error?.message},404);
    cleanup=(log.metadata?.external_cleanup||{}) as Cleanup;
    studentName=String(log.before_data?.full_name||"Deleted student");
    authUserId=String(cleanup.auth_user_id||"");
  }else{
    const studentId=typeof body.student_id==="string"?body.student_id:"";
    if(!/^[0-9a-f-]{36}$/i.test(studentId))return json({error:"A valid student_id is required"},400);
    const {data:target,error:targetError}=await admin.from("students").select("id,student_number,profiles:profile_id(id,full_name,email,role)").eq("id",studentId).maybeSingle();
    if(targetError||!target)return json({error:"Student not found",detail:targetError?.message},404);
    const profile=Array.isArray(target.profiles)?target.profiles[0]:target.profiles;
    if(!profile||profile.role!=="student")return json({error:"Target is not a student account"},400);
    studentName=String(profile.full_name||target.student_number||"Student");
    if(typeof body.confirm_name!=="string"||body.confirm_name.trim()!==studentName)
      return json({error:"Typed student name does not match"},400);
    const {data:job,error}=await caller.rpc("admin_begin_student_deletion",{p_student_id:studentId});
    if(error||!job?.success)return json({error:"Database deletion failed; no account rows were committed",detail:error?.message},500);
    auditId=Number(job.audit_id);
    cleanup={status:"pending",storage_remaining:job.storage_remaining||[],auth_user_id:job.auth_user_id,auth_pending:true,last_error:null};
    authUserId=String(job.auth_user_id||"");
  }

  const remaining: Array<{bucket:string;path:string}> = [...(cleanup.storage_remaining||[])];
  const grouped=new Map<string,string[]>();
  for(const f of remaining){if(!f.bucket||!f.path)continue;grouped.set(f.bucket,[...(grouped.get(f.bucket)||[]),f.path]);}
  const failedFiles: Array<{bucket:string;path:string}>=[];
  const storageErrors:string[]=[];
  for(const [bucket,paths] of grouped){
    const {error}=await admin.storage.from(bucket).remove(paths);
    if(error){storageErrors.push(bucket+": "+error.message);for(const path of paths)failedFiles.push({bucket,path});}
  }
  const authPending=Boolean(cleanup.auth_pending??true);
  let authErrorMessage:string|null=null;
  if(failedFiles.length===0&&authPending&&authUserId){
    const {data:existing,error:lookupError}=await admin.auth.admin.getUserById(authUserId);
    if(lookupError && !/not found|does not exist/i.test(lookupError.message)){
      authErrorMessage=lookupError.message;
    } else if(existing?.user){
      const {error}=await admin.auth.admin.deleteUser(authUserId);
      if(error)authErrorMessage=error.message;
    }
  }
  const authStillPending=failedFiles.length>0||Boolean(authErrorMessage)||(authPending&&!authUserId);
  const status=failedFiles.length===0&&!authStillPending?"complete":"pending";
  const updated:Cleanup={
    status,storage_remaining:failedFiles,
    auth_user_id:authUserId,
    auth_pending:authStillPending,
    last_error:[...storageErrors,...(authErrorMessage?[authErrorMessage]:[])].join("; ")||null
  };
  const {error:updateError}=await admin.from("audit_logs").update({
    metadata:{deletion_job:true,external_cleanup:updated},
    after_data:{database_rows_deleted:true,external_cleanup:status}
  }).eq("id",auditId);
  if(updateError)return json({success:false,audit_id:auditId,status:"pending",error:"External cleanup ran but its audit status could not be saved",detail:updateError.message,storage_remaining:failedFiles,auth_pending:authStillPending},500);
  return json({
    success:status==="complete",audit_id:auditId,status,
    message:status==="complete"?"Student account and external resources deleted.":"Student account is deleted from the portal; external cleanup remains and can be retried.",
    storage_remaining:failedFiles,auth_pending:authStillPending,error:updated.last_error
  },status==="complete"?200:202);
});
