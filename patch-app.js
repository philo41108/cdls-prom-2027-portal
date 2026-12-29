const fs=require('fs');
const path='cdls-prom-portal/src/app.js';
let s=fs.readFileSync(path,'utf8');
function between(start,end,replacement){const a=s.indexOf(start);if(a<0)throw Error('Missing start: '+start);const b=s.indexOf(end,a);if(b<0)throw Error('Missing end: '+end);s=s.slice(0,a)+replacement+s.slice(b);}
const needle="function toast(message, kind='ok') { const el=$('#toast'); if(!el) return; el.textContent=message; el.className=\`toast show \${kind}\`; setTimeout(()=>el.classList.remove('show'),3200); }\n";
const helper=String.raw`function toast(message, kind='ok') { const el=$('#toast'); if(!el) return; el.textContent=message; el.className=\`toast show \${kind}\`; setTimeout(()=>el.classList.remove('show'),3200); }
function portalDialogRoot(){let root=$('#portal-dialog-root');if(!root){root=document.createElement('div');root.id='portal-dialog-root';document.body.appendChild(root);}return root;}
function showPortalDialog({title,description='',fields=[],submitLabel='Save',cancelLabel='Cancel',danger=false}){
 return new Promise(resolve=>{
  const root=portalDialogRoot(),fieldId=i=>\`portal-dialog-field-\${i}\`;
  root.innerHTML=\`<div class="modal-backdrop" data-dialog-backdrop><form class="modal" role="dialog" aria-modal="true" aria-labelledby="portal-dialog-title" id="portal-dialog-form"><div class="panel-head"><div><span class="eyebrow">CDLS PROM 2027</span><h3 id="portal-dialog-title">\${esc(title)}</h3></div><button class="close-detail" type="button" id="portal-dialog-close" aria-label="Close">✕</button></div>\${description?\`<p class="muted-text">\${esc(description)}</p>\`:''}\${fields.map((f,i)=>\`<label for="\${fieldId(i)}">\${esc(f.label)}</label><input id="\${fieldId(i)}" name="\${esc(f.name)}" type="\${esc(f.type||'text')}" value="\${esc(f.value??'')}" placeholder="\${esc(f.placeholder||'')}" \${f.required===false?'':'required'} \${f.min!==undefined?\`min="\${esc(f.min)}"\`:''} \${f.max!==undefined?\`max="\${esc(f.max)}"\`:''} \${f.step!==undefined?\`step="\${esc(f.step)}"\`:''}>\`).join('')}<div class="modal-actions"><button class="small-button" type="button" id="portal-dialog-cancel">\${esc(cancelLabel)}</button><button class="\${danger?'danger-button':'primary'}" type="submit">\${esc(submitLabel)}</button></div></form></div>\`;
  const finish=value=>{root.innerHTML='';document.removeEventListener('keydown',onKey);resolve(value);};
  const onKey=e=>{if(e.key==='Escape'&&root.innerHTML)finish(null);};document.addEventListener('keydown',onKey);
  $('#portal-dialog-close').onclick=()=>finish(null);$('#portal-dialog-cancel').onclick=()=>finish(null);
  $('[data-dialog-backdrop]',root).onclick=e=>{if(e.target===e.currentTarget)finish(null);};
  $('#portal-dialog-form').onsubmit=e=>{e.preventDefault();finish(Object.fromEntries(fields.map((f,i)=>[f.name,$(\`#\${fieldId(i)}\`,root).value])));};
  root.querySelector('input')?.focus();
 });
}
function showPortalMessage({title,content,copyText=null,copyLabel='Copy'}){
 return new Promise(resolve=>{const root=portalDialogRoot();root.innerHTML=\`<div class="modal-backdrop"><div class="modal" role="dialog" aria-modal="true" aria-labelledby="portal-message-title"><div class="panel-head"><div><span class="eyebrow">CDLS PROM 2027</span><h3 id="portal-message-title">\${esc(title)}</h3></div></div>\${content}<div class="modal-actions">\${copyText!==null?\`<button class="small-button" id="portal-message-copy">\${esc(copyLabel)}</button>\`:''}<button class="primary" id="portal-message-done">Done</button></div></div></div>\`;$('#portal-message-done').onclick=()=>{root.innerHTML='';resolve();};if(copyText!==null)$('#portal-message-copy').onclick=async()=>{try{await navigator.clipboard.writeText(copyText);toast('Copied to clipboard.');}catch{toast('Clipboard access was unavailable.','error');}};});
}
`;
if(!s.includes(needle))throw Error('toast anchor missing');
s=s.replace(needle,helper+'\n',1);
between(" $('#reset-student-password').onclick=", "\n $('#individual-payment-form')", String.raw` $('#reset-student-password').onclick=async()=>{const ok=await showPortalDialog({title:'Reset student password',description:'Generate a temporary password. The student must change it at their next sign-in.',fields:[],submitLabel:'Generate password',danger:true});if(ok===null)return;const {data,error}=await supabase.functions.invoke('admin-reset-student-password',{body:{user_id:st.profile_id}});if(error||data?.error){toast(error?.message||data.error,'error');return;}await showPortalMessage({title:'Temporary password generated',content:\`<p class="muted-text">Share this password securely with \${esc(st.email)}. It will be shown only once, and the student must change it after signing in.</p><label>Email</label><div class="credential-value">\${esc(st.email)}</div><label>Temporary password</label><div class="credential-value password-value">\${esc(data.temporary_password)}</div>\`,copyText:\`Email: \${st.email}\\nTemporary password: \${data.temporary_password}\`,copyLabel:'Copy credentials'});};`);
between(" detail.querySelectorAll('[data-edit-student-due]')", "\n $('#individual-fee-form')", String.raw` detail.querySelectorAll('[data-edit-student-due]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Change instalment deadline',description:'Choose the new deadline and provide a reason for the audit log.',fields:[{name:'due',label:'New deadline',type:'date',value:b.dataset.due},{name:'reason',label:'Reason'}],submitLabel:'Save deadline'});if(!v)return;const {error}=await supabase.rpc('admin_update_student_obligation_due_date',{p_student_id:id,p_obligation_id:b.dataset.editStudentDue,p_due_at:v.due,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Student deadline updated.');await studentDetail(id,rows);});`);
between(" detail.querySelectorAll('[data-waive-student]')", "\n detail.querySelectorAll('[data-reinstate]')", String.raw` detail.querySelectorAll('[data-waive-student]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Waive late fee',description:\`Outstanding amount: \${money(b.dataset.remaining)}. Enter the amount to waive and the required reason.\`,fields:[{name:'amount',label:'Amount to waive (EGP)',type:'number',min:'0.01',step:'0.01'},{name:'reason',label:'Reason for waiver'}],submitLabel:'Record waiver',danger:true});if(!v)return;const {error}=await supabase.rpc('waive_obligation_amount',{p_obligation_id:b.dataset.waiveStudent,p_amount_minor:Math.round(Number(v.amount)*100),p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Student late-fee waiver recorded.');await studentDetail(id,rows);});`);
between(" detail.querySelectorAll('[data-reinstate]')", "\n detail.querySelectorAll('[data-proof]')", String.raw` detail.querySelectorAll('[data-reinstate]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Reinstate waived amount',description:\`Remaining waived amount: \${money(b.dataset.remainder)}. Enter the amount and reason.\`,fields:[{name:'amount',label:'Amount to reinstate (EGP)',type:'number',min:'0.01',step:'0.01'},{name:'reason',label:'Reason for reinstatement'}],submitLabel:'Reinstate amount'});if(!v)return;const {error}=await supabase.rpc('reinstate_obligation_waiver',{p_waiver_id:b.dataset.reinstate,p_amount_minor:Math.round(Number(v.amount)*100),p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Waiver reinstatement recorded.');await studentDetail(id,rows);});`);
between(" $('#reject-proof')?.addEventListener", "\n}", String.raw` $('#reject-proof')?.addEventListener('click',async()=>{const v=await showPortalDialog({title:'Reject payment proof',description:'A reason is required and will be recorded in the audit log.',fields:[{name:'reason',label:'Reason for rejection'}],submitLabel:'Reject proof',danger:true});if(!v)return;const {error}=await supabase.rpc('reject_payment_proof',{p_proof_id:p.id,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Proof rejected.');await proofsPage();});`);
between(" $('.content').querySelectorAll('[data-waive]')", "\n $('.content').querySelectorAll('[data-reverse]')", String.raw` $('.content').querySelectorAll('[data-waive]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Waive late fee',description:\`Outstanding amount: \${money(b.dataset.remaining)}. Enter the amount to waive and the required reason.\`,fields:[{name:'amount',label:'Amount to waive (EGP)',type:'number',min:'0.01',step:'0.01'},{name:'reason',label:'Reason for waiver'}],submitLabel:'Record waiver',danger:true});if(!v)return;const {error}=await supabase.rpc('waive_obligation_amount',{p_obligation_id:b.dataset.waive,p_amount_minor:Math.round(Number(v.amount)*100),p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Late fee waiver recorded.');await financePage();});`);
between(" $('.content').querySelectorAll('[data-reverse]')", "\n $('.content').querySelectorAll('[data-edit-round]')", String.raw` $('.content').querySelectorAll('[data-reverse]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Reverse confirmed payment',description:'This action is permanent. Enter a reason for the audit log.',fields:[{name:'reason',label:'Reason for reversal'}],submitLabel:'Reverse payment',danger:true});if(!v)return;const {error}=await supabase.rpc('reverse_confirmed_payment',{p_payment_id:b.dataset.reverse,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Payment reversal recorded.');await financePage();});`);
between(" $('.content').querySelectorAll('[data-edit-round]')", "\n $('#global-extension-form')", String.raw` $('.content').querySelectorAll('[data-edit-round]').forEach(b=>b.onclick=async()=>{
  const r=rounds.data.find(x=>x.id===b.dataset.editRound);if(!r)return;
  const v=await showPortalDialog({title:'Edit deposit round',description:'Update the round details. A reason is required for the audit log.',fields:[{name:'name',label:'Round name',value:r.name},{name:'description',label:'Description',value:r.description||'',required:false},{name:'amount',label:'Amount per student (EGP)',type:'number',min:'0.01',step:'0.01',value:(Number(r.amount_minor)/100).toFixed(2)},{name:'due',label:'Due date',type:'date',value:r.due_at},{name:'fee',label:'Late fee (EGP)',type:'number',min:'0',step:'0.01',value:(Number(r.late_fee_minor)/100).toFixed(2)},{name:'reason',label:'Reason for editing'}],submitLabel:'Save round'});if(!v)return;
  const {error}=await supabase.rpc('edit_deposit_round',{p_round_id:r.id,p_name:v.name.trim(),p_description:v.description.trim(),p_amount_minor:Math.round(Number(v.amount)*100),p_due_at:v.due,p_late_fee_minor:Math.round(Number(v.fee)*100),p_reason:v.reason.trim()});
  if(error){toast(error.message,'error');return;}toast('Payment round updated.');await financePage();
 });`);
between(" $('.content').querySelectorAll('[data-clear-override]')", "\n}", String.raw` $('.content').querySelectorAll('[data-clear-override]').forEach(b=>b.onclick=async()=>{const [userId,permissionKey]=b.dataset.clearOverride.split('|');const v=await showPortalDialog({title:'Clear permission override',description:\`Clear the individual override for \${titleCase(permissionKey)}.\`,fields:[{name:'reason',label:'Reason for clearing this override'}],submitLabel:'Clear override',danger:true});if(!v)return;const {error}=await supabase.rpc('clear_committee_user_permission_override',{p_user_id:userId,p_permission_key:permissionKey,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Individual override cleared.');await settingsPage();});`);
s=s.replace("if(!confirm(\`Create \${data.count} late fees totalling \${money(data.total_fee_minor)}?\`))return;", "if(!await showPortalDialog({title:'Confirm late-fee assessment',description:\`Create \${data.count} late fees totalling \${money(data.total_fee_minor)}?\`,fields:[],submitLabel:'Assess late fees',danger:true}))return;");
s=s.replace("if(!confirm(\`Extend all active instalment deadlines through \${$('#global-extension-date').value}? Existing payments and assessed fees will remain in the ledger.\`))return;", "if(!await showPortalDialog({title:'Confirm global deadline extension',description:\`Extend all active instalment deadlines through \${$('#global-extension-date').value}? Existing payments and assessed fees will remain in the ledger.\`,fields:[],submitLabel:'Extend deadlines',danger:true}))return;");
const oldCredit="const credit=(p.data||[]).filter(x=>x.status==='confirmed').reduce((s,x)=>s+Math.max(0,Number(x.amount_minor)-alloc.filter(a=>a.payment_id===x.id).reduce((t,a)=>t+Number(a.amount_minor),0)),0);";
const newCredit="const credit=await supabase.rpc('student_available_credit').then(r=>{if(r.error)throw r.error;return r.data});";
if(s.includes(oldCredit))s=s.replace(oldCredit,newCredit);
const count=(s.match(/prompt\s*\(/g)||[]).length;
if(count!==0)throw Error('prompt() remains: '+count);
if(/\b(confirm|alert)\s*\(/.test(s))throw Error('Native confirm/alert remains');
// String.raw preserves escape characters; remove the escapes used only to nest template literals in this patch source.
const slash=String.fromCharCode(92); s=s.split(slash+'`').join('`').split(slash+'${').join('${');

// Mobile account controls: duplicate account identity and sign-out in the visible header.
const signoutLine="  $('#signout').onclick=async()=>{if(impersonation)await supabase.rpc('end_student_impersonation',{p_session_id:impersonation.sessionId});await supabase.auth.signOut();};";
const signoutReplacement="  const signOutPortal=async()=>{if(impersonation)await supabase.rpc('end_student_impersonation',{p_session_id:impersonation.sessionId});await supabase.auth.signOut();};\n  $('#signout').onclick=signOutPortal;\n  const mobileSignout=$('#mobile-signout');if(mobileSignout)mobileSignout.onclick=signOutPortal;";
if(!s.includes(signoutLine))throw Error('sign-out handler anchor missing');
s=s.replace(signoutLine,signoutReplacement);
const topbarEnd='</div></header><section class="content">\${content}</section>';
const mobileAccount='<div class="mobile-account"><div class="mobile-account-copy"><b>\${esc(profile?.full_name||"User")}</b><small>\${esc(session?.user?.email||"")} · \${esc((profile?.role||"").replace("_"," "))}</small></div><button class="signout" id="mobile-signout">Sign out</button></div></div></header><section class="content">\${content}</section>';
if(!s.includes(topbarEnd))throw Error('topbar anchor missing');
s=s.replace(topbarEnd,mobileAccount);
fs.writeFileSync(path,s);
const cssPath='cdls-prom-portal/src/styles.css';
let css=fs.readFileSync(cssPath,'utf8');
const mobileFix='\n@media(max-width:700px){.login-wrap{grid-template-columns:1fr;min-height:100svh}.login-card{width:min(420px,calc(100% - 36px));padding:34px 0}.login-brand{padding-bottom:42px}.login-aside{display:none}.content{overflow-x:hidden}.panel{padding:16px}.table-wrap{max-width:100%}.metrics-grid{grid-template-columns:repeat(2,minmax(0,1fr))}.metric{padding:15px 13px}.metric strong{font-size:19px}.section-grid{grid-template-columns:minmax(0,1fr)}}\n';
if(!css.includes('.login-wrap{grid-template-columns:1fr;min-height:100svh}'))css+=mobileFix;

const mobileNavFix='
@media(max-width:760px){
 .sidebar{width:100%;min-width:0;padding:12px 12px 10px;overflow:hidden}
 .sidebar nav{display:flex;flex-wrap:nowrap;overflow-x:auto;overflow-y:hidden;max-width:100%;min-width:0;gap:6px;scrollbar-width:thin;-webkit-overflow-scrolling:touch;touch-action:pan-x}
 .nav-item{flex:0 0 auto;white-space:nowrap}
 .side-bottom{display:none}
 .mobile-account{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 12px;background:#172235;color:#fff}
 .mobile-account-copy{min-width:0;display:flex;flex-direction:column;gap:3px}
 .mobile-account-copy b{font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
 .mobile-account-copy small{font-size:10px;color:#b9c4d6;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
 .mobile-account .signout{flex:0 0 auto;background:#25324a;border-color:#526079;color:#fff;padding:9px 12px}
 .metrics-grid .metric strong{white-space:normal;overflow-wrap:anywhere;overflow:visible;text-overflow:clip;font-size:clamp(14px,4vw,19px);line-height:1.2}
 .content .table-wrap table{min-width:680px}
 .content .table-wrap th:first-child,.content .table-wrap td:first-child{min-width:190px}
}
';
if(!css.includes('.mobile-account{display:flex'))css+=mobileNavFix;
fs.writeFileSync(cssPath,css);
console.log('patched app.js; prompt()=0; confirm()=0; alert()=0; ledger credit RPC='+(s.includes("rpc('student_available_credit')")?'present':'not found'));
