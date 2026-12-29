import { createClient } from "npm:@supabase/supabase-js@2.121.0";
const corsHeaders = {"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS"};
const json=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers:{...corsHeaders,"Content-Type":"application/json"}});
function temporaryPassword(){const alphabet="ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%";const bytes=new Uint8Array(24);crypto.getRandomValues(bytes);return Array.from(bytes,b=>alphabet[b%alphabet.length]).join("");}
Deno.serve(async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:corsHeaders});
 if(req.method!=="POST")return json({error:"Method not allowed"},405);
 const authHeader=req.headers.get("Authorization")??"",token=authHeader.startsWith("Bearer ")?authHeader.slice(7):"";
 if(!token)return json({error:"Authentication required"},401);
 const url=Deno.env.get("SUPABASE_URL"),serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
 if(!url||!serviceKey)return json({error:"Server configuration is incomplete"},500);
 const admin=createClient(url,serviceKey,{auth:{autoRefreshToken:false,persistSession:false,detectSessionInUrl:false}});\n // All privileged database operations, including enrolment and rollback, use this service-role client.\n const serviceDb=admin;
 const {data:authData,error:authError}=await admin.auth.getUser(token);
 if(authError||!authData.user)return json({error:"Invalid session"},401);
 const actorId=authData.user.id;
 const {data:actor,error:actorError}=await admin.from("profiles").select("id,role,is_active,must_change_password").eq("id",actorId).maybeSingle();
 if(actorError||!actor||actor.role!=="super_admin"||!actor.is_active||actor.must_change_password)return json({error:"Only an active Super Admin can create accounts"},403);
 let body:any;try{body=await req.json();}catch{return json({error:"Invalid JSON body"},400);}
 const email=String(body.email??"").trim().toLowerCase(),fullName=String(body.full_name??"").trim(),role=String(body.role??"");
 const studentNumber=String(body.student_number??"").trim(),packageFee=Number(body.package_fee_minor??850000);
 if(!email||!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email))return json({error:"A valid email is required"},400);
 if(!fullName)return json({error:"Full name is required"},400);
 if(role!=="student"&&role!=="committee_member")return json({error:"Role must be student or committee_member"},400);
 if(role==="student"&&!studentNumber)return json({error:"Student number is required for student accounts"},400);
 if(role==="student"&&(!Number.isSafeInteger(packageFee)||packageFee<=0))return json({error:"Invalid package fee"},400);
 let userId:string|null=null,profileInserted=false,studentInserted=false;
 const rollback=async()=>{const failures:string[]=[];if(studentInserted&&userId){const {data:student}=await admin.from("students").select("id").eq("profile_id",userId).maybeSingle();if(student){const {error}=await serviceDb.from("obligations").delete().eq("student_id",student.id);if(error)failures.push("student obligations: "+error.message);}const {error}=await admin.from("students").delete().eq("profile_id",userId);if(error)failures.push("student row: "+error.message);}if(profileInserted&&userId){const {error}=await admin.from("profiles").delete().eq("id",userId);if(error)failures.push("profile row: "+error.message);}if(userId){const {error}=await admin.auth.admin.deleteUser(userId);if(error)failures.push("Auth user: "+error.message);}return failures;};
 try{
  const password=temporaryPassword();
  const {data:created,error:createError}=await admin.auth.admin.createUser({email,password,email_confirm:true});
  if(createError||!created.user){const message=createError?.message??"Could not create Auth user";const duplicate=createError?.code==="email_exists"||/already been registered|already exists/i.test(message);console.error("admin-create-account Auth create failed",{code:createError?.code??null,message});return json({error:duplicate?"A user with this email address has already been registered":message,stage:"auth_user_create",code:createError?.code??null},duplicate?409:400);}
  userId=created.user.id;
  const {error:profileError}=await admin.from("profiles").insert({id:userId,full_name:fullName,email,role,is_active:true,must_change_password:true});
  if(profileError)throw Object.assign(new Error(profileError.message),{stage:"profile_insert",code:profileError.code});
  profileInserted=true;
  if(role==="student"){
   const {data:student,error:studentError}=await admin.from("students").insert({profile_id:userId,student_number:studentNumber,package_fee_minor:packageFee,is_active:true}).select("id").single();
   if(studentError||!student)throw Object.assign(new Error(studentError?.message??"Student row was not returned"),{stage:"student_insert",code:studentError?.code});
   studentInserted=true;
   const {data:rounds,error:roundError}=await serviceDb.from("deposit_rounds").select("id,name,amount_minor,due_at").order("sequence_no",{ascending:true});
   if(roundError)throw Object.assign(new Error(roundError.message),{stage:"deposit_rounds_read",code:roundError.code});
   if(rounds?.length){
    const obligations=rounds.map((round:any)=>({student_id:student.id,deposit_round_id:round.id,obligation_type:"instalment",description:round.name,amount_minor:round.amount_minor,due_at:round.due_at,created_by:actorId}));
    const {error:obligationError}=await serviceDb.from("obligations").insert(obligations);
    if(obligationError)throw Object.assign(new Error(obligationError.message),{stage:"deposit_obligations_insert",code:obligationError.code});
   }
  }
  const {error:auditError}=await admin.from("audit_logs").insert({actor_type:"user",actor_user_id:actorId,action_key:"account_created",entity_type:"profile",entity_id:userId,after_data:{full_name:fullName,email,role,student_number:role==="student"?studentNumber:null},metadata:{source:"admin-create-account",temporary_password_issued:true}});
  if(auditError)throw Object.assign(new Error(auditError.message),{stage:"audit_insert",code:auditError.code});
  return json({success:true,user_id:userId,email,full_name:fullName,role,temporary_password:password,must_change_password:true});
 }catch(error){const stage=(error as any)?.stage??"unexpected",message=error instanceof Error?error.message:String(error);console.error("admin-create-account failed",{stage,message,code:(error as any)?.code??null});const failures=await rollback();if(failures.length){console.error("admin-create-account rollback incomplete",{stage,failures,userId});return json({error:"Account creation failed and cleanup was incomplete. Contact the administrator before retrying.",stage,detail:message,rollback_failures:failures},500);}return json({error:message,stage,rolled_back:Boolean(userId)},500);}
});