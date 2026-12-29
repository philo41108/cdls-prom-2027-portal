import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.121.0';
import { SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY } from './config.js';

const $ = (s, root=document) => root.querySelector(s);
const money = (minor=0) => new Intl.NumberFormat('en-EG',{style:'currency',currency:'EGP',maximumFractionDigits:2}).format(Number(minor||0)/100);
const date = (v) => v ? new Date(v+'T00:00:00').toLocaleDateString('en-GB',{day:'2-digit',month:'short',year:'numeric'}) : '—';
const esc = (v='') => String(v).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const app = $('#app');
let supabase, session, profile, student, activeTab='overview', currentStudentDetail=null, impersonation=null, permissionCache={};

function toast(message, kind='ok') { const el=$('#toast'); if(!el) return; el.textContent=message; el.className=`toast show ${kind}`; setTimeout(()=>el.classList.remove('show'),3200); }
function button(label, attrs='') { return `<button ${attrs}>${label}</button>`; }
function shell(content) {
  app.innerHTML = `<div class="layout"><aside class="sidebar"><div class="brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="side-label">WORKSPACE</div><nav id="nav"></nav><div class="side-bottom"><div class="profile-mini"><div class="avatar">${esc((profile?.full_name||'U').slice(0,1).toUpperCase())}</div><div><b>${esc(profile?.full_name||'User')}</b><small>${esc((profile?.role||'').replace('_',' '))}</small></div></div><button class="signout" id="signout"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M10 17l5-5-5-5M15 12H3M21 4v16"/></svg><span>Sign out</span></button></div></aside><main class="main"><header class="topbar"><div><span class="eyebrow">PAYMENT MANAGEMENT</span><h1 id="page-title">${activeTab==='overview'?'Overview':titleCase(activeTab)}</h1></div><div class="top-actions"><span class="status-pill"><i></i> Secure portal</span><div class="top-avatar">${esc((profile?.full_name||'U').slice(0,1).toUpperCase())}</div></div></header><section class="content">${content}</section></main></div><div id="toast" class="toast"></div>`;
  $('#signout').onclick=async()=>{if(impersonation)await supabase.rpc('end_student_impersonation',{p_session_id:impersonation.sessionId});await supabase.auth.signOut();};
  renderNav();
}
function titleCase(s){return s.split('_').map(x=>x[0]?.toUpperCase()+x.slice(1)).join(' ')}
function renderNav(){
  const items=[['overview','◫','Overview']];
  if(profile.role==='student') items.push(['payments','↗','Payments']);
  if(profile.role!=='student'){if(profile.role==='super_admin'||permissionCache.view_students)items.push(['students','♙','Students']);if(profile.role==='super_admin'||permissionCache.view_proofs)items.push(['proofs','▤','Payment proofs']);if(profile.role==='super_admin'||['record_payments','create_deposit_rounds','add_late_fees','waive_late_fees','reverse_payments','view_financial_records'].some(k=>permissionCache[k]))items.push(['finance','＄','Finance']);}
  if(profile.role==='super_admin') items.push(['accounts','♙','Account management'],['settings','⚙','Permissions & settings'],['audit','◷','Audit log']);
  $('#nav').innerHTML=items.map(([id,ico,label])=>`<button class="nav-item ${activeTab===id?'active':''}" data-tab="${id}"><span>${ico}</span>${label}</button>`).join('');
  $('#nav').querySelectorAll('[data-tab]').forEach(b=>b.onclick=()=>{activeTab=b.dataset.tab;loadTab();});
}
function loginScreen(message=''){
  app.innerHTML=`<div class="login-wrap"><div class="login-card"><div class="brand login-brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="login-copy"><span class="eyebrow">PAYMENT PORTAL</span><h1>Your prom.<br><em>Your account.</em></h1><p>Sign in to view your payment status, instalments and account activity.</p></div><form id="login-form"><label>Email address</label><input id="email" type="email" autocomplete="username" placeholder="you@example.com" required><label>Password</label><input id="password" type="password" autocomplete="current-password" placeholder="Enter your password" required><div class="form-error">${esc(message)}</div><button class="primary wide" type="submit">Sign in <span>→</span></button></form><div class="login-foot">Need access? Contact the Prom committee administrator.</div></div><div class="login-aside"><div class="orb orb-one"></div><div class="orb orb-two"></div><div class="aside-copy"><span>ONE CLASS. ONE NIGHT.</span><h2>Make it<br>count.</h2><p>All your Prom 2027 payments, in one place.</p></div><div class="aside-bottom">COLLEGE DE LA SALLE · 2027</div></div></div>`;
  $('#login-form').onsubmit=async e=>{e.preventDefault();const btn=e.submitter;btn.disabled=true;btn.textContent='Signing in…';const {error}=await supabase.auth.signInWithPassword({email:$('#email').value.trim(),password:$('#password').value});if(error){loginScreen(error.message);return;}await loadUser();};
}
function passwordChangeScreen(message=''){
 app.innerHTML=`<div class="login-wrap"><div class="login-card"><div class="brand login-brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="login-copy"><span class="eyebrow">ACCOUNT SECURITY</span><h1>Set your<br><em>new password.</em></h1><p>This account was created with a temporary password. Choose a new password before entering the portal.</p></div><form id="password-form"><label>New password</label><input id="new-password" type="password" minlength="10" autocomplete="new-password" placeholder="At least 10 characters" required><label>Confirm new password</label><input id="confirm-password" type="password" minlength="10" autocomplete="new-password" placeholder="Enter it again" required><div class="form-error">${esc(message)}</div><button class="primary wide" type="submit">Update password <span>→</span></button></form><div class="login-foot">Your temporary password will no longer work after this change.</div></div><div class="login-aside"><div class="aside-copy"><span>CDLS PROM 2027</span><h2>Secure<br>your account.</h2><p>One quick step before you continue.</p></div><div class="aside-bottom">COLLEGE DE LA SALLE · 2027</div></div></div>`;
 $('#password-form').onsubmit=async e=>{e.preventDefault();const next=$('#new-password').value;const confirm=$('#confirm-password').value;if(next.length<10){passwordChangeScreen('Use at least 10 characters.');return;}if(next!==confirm){passwordChangeScreen('The passwords do not match.');return;}const b=e.submitter;b.disabled=true;b.textContent='Updating…';const {error}=await supabase.auth.updateUser({password:next});if(error){passwordChangeScreen(error.message);return;}const {error:completeError}=await supabase.rpc('complete_password_change');if(completeError){passwordChangeScreen(completeError.message);return;}toast('Password updated.');await loadUser();};
}

async function refreshPermissions(){
 permissionCache={};if(!profile)return;if(profile.role==='super_admin'){['view_students','view_proofs','view_financial_records','record_payments','create_deposit_rounds','add_late_fees','waive_late_fees','reverse_payments','approve_proofs','reject_proofs','view_reports'].forEach(k=>permissionCache[k]=true);return;}
 const keys=['view_students','view_proofs','view_financial_records','record_payments','create_deposit_rounds','add_late_fees','waive_late_fees','reverse_payments','approve_proofs','reject_proofs','view_reports'];
 const values=await Promise.all(keys.map(async k=>{const {data}=await supabase.rpc('has_permission',{required_permission:k});return [k,data===true];}));permissionCache=Object.fromEntries(values);
}
async function loadUser(){
  const {data:{session:s}}=await supabase.auth.getSession();session=s;
  if(!session){loginScreen();return;}
  const {data:p,error}=await supabase.from('profiles').select('*').eq('id',session.user.id).maybeSingle();
  if(error||!p||!p.is_active){await supabase.auth.signOut();loginScreen(error?.message||'Your account is not active. Contact the administrator.');return;}
  profile=p;
  if(profile.must_change_password){passwordChangeScreen();return;}
  if(profile.role==='student'){
    const {data:st}=await supabase.from('students').select('*').eq('profile_id',profile.id).maybeSingle();student=st;
    if(!student){await supabase.auth.signOut();loginScreen('Your student record has not been linked yet. Please contact the committee.');return;}
  } else if(profile.role==='super_admin'){
    const {data:openSession}=await supabase.from('impersonation_sessions').select('id,student_id').eq('admin_user_id',profile.id).is('ended_at',null).order('started_at',{ascending:false}).limit(1).maybeSingle();
    if(openSession)impersonation={sessionId:openSession.id,studentId:openSession.student_id};
  }
  await refreshPermissions();activeTab='overview';shell('');await loadTab();
}
async function loadTab(){
  renderNav();$('#page-title').textContent=activeTab==='overview'?'Overview':titleCase(activeTab);
  $('.content').innerHTML='<div class="loading-line">Loading your workspace…</div>';
  try{
    if(impersonation){await impersonatedStudentTab();return;}
    if(activeTab==='overview') profile.role==='student'?await studentOverview():await adminOverview();
    else if(activeTab==='payments') await studentPayments();
    else if(activeTab==='students') await studentsPage();
    else if(activeTab==='proofs') await proofsPage();
    else if(activeTab==='finance') await financePage();
    else if(activeTab==='accounts') await accountsPage();
    else if(activeTab==='settings') await settingsPage();
    else if(activeTab==='audit') await auditPage();
  }catch(e){$('.content').innerHTML=`<div class="empty-state"><b>Could not load this section</b><p>${esc(e.message||String(e))}</p></div>`;}
}
async function studentData(id){
  const [o,p,a,w,proofs,creditResult]=await Promise.all([
    supabase.from('obligations').select('*').eq('student_id',id).order('due_at'),
    supabase.from('payments').select('*').eq('student_id',id).order('payment_date',{ascending:false}),
    supabase.from('payment_allocations').select('*'),
    supabase.from('obligation_waivers').select('*'),
    supabase.from('payment_proofs').select('*').eq('student_id',id).order('submitted_at',{ascending:false}),
    supabase.rpc('student_available_credit')
  ]);
  for(const x of [o,p,a,w,proofs]) if(x.error) throw x.error;
  if(creditResult.error) throw creditResult.error;
  const alloc=a.data||[],waivers=w.data||[];
  const outstanding=(o.data||[]).map(ob=>{const paid=alloc.filter(x=>x.obligation_id===ob.id).reduce((s,x)=>s+Number(x.amount_minor),0);const waived=waivers.filter(x=>x.obligation_id===ob.id).reduce((s,x)=>s+Number(x.amount_minor),0);return {...ob,remaining:Math.max(0,Number(ob.amount_minor)-paid-waived),paid,waived};});
  const paid=(p.data||[]).reduce((s,x)=>s+Number(x.amount_minor),0);
  const credit=Number(creditResult.data||0);
  return {obligations:outstanding,payments:p.data||[],proofs:proofs.data||[],paid,credit,due:outstanding.reduce((s,x)=>s+x.remaining,0)};
}
