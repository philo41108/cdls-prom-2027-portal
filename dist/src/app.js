import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.121.0';
import { SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY } from './config.js';

const $ = (s, root=document) => root.querySelector(s);
function studentAvailableCreditMinor(paidMinor,allocatedMinor,refundedMinor){return Math.max(0,Number(paidMinor||0)-Number(allocatedMinor||0)-Number(refundedMinor||0));}
const money = (minor=0) => new Intl.NumberFormat('en-EG',{style:'currency',currency:'EGP',maximumFractionDigits:2}).format(Number(minor||0)/100);
const proofAmountDifference = p => p.approved_amount_minor!==null&&p.approved_amount_minor!==undefined&&Number(p.approved_amount_minor)!==Number(p.claimed_amount_minor) ? `<small>Claimed ${money(p.claimed_amount_minor)} - approved ${money(p.approved_amount_minor)}</small>` : '';
const date = (v) => v ? new Date(v+'T00:00:00').toLocaleDateString('en-GB',{day:'2-digit',month:'short',year:'numeric'}) : '—';
const localDateInputValue=()=>{const now=new Date();return `${now.getFullYear()}-${String(now.getMonth()+1).padStart(2,'0')}-${String(now.getDate()).padStart(2,'0')}`;};
const esc = (v='') => String(v).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

const app = $('#app');
function applyTableDataLabels(root){
 root.querySelectorAll('table').forEach(table=>{
  const headerRows=table.tHead?.rows;
  const headers=headerRows?.length?[...headerRows[headerRows.length-1].cells]:[];
  if(!headers.length)return;
  const labels=headers.map(cell=>cell.textContent.trim());
  table.querySelectorAll('tbody tr').forEach(row=>{
   [...row.cells].forEach((cell,index)=>{
    if(labels[index])cell.setAttribute('data-label',labels[index]);
   });
  });
 });
}
let tableLabelObserverTimer;
if(typeof MutationObserver!=='undefined'){
 const tableLabelObserver=new MutationObserver(()=>{
  clearTimeout(tableLabelObserverTimer);
  tableLabelObserverTimer=setTimeout(()=>{
   const content=app.querySelector('.content');
   if(content)applyTableDataLabels(content);
  },40);
 });
 tableLabelObserver.observe(app,{childList:true,subtree:true});
 const initialContent=app.querySelector('.content');
 if(initialContent)applyTableDataLabels(initialContent);
}

let supabase, session, profile, student, activeTab='today', currentStudentDetail=null, impersonation=null, permissionCache={}, studentMaintenanceEnabled=false, paymentIntent=null;
let routeParams=new URLSearchParams(),pendingRecoveryTokenHash=null,lastResetTokenHash=null,recoveryNeedsNewPassword=false;
const paymentProofById=new Map();
const ROUTE_TABS=new Set(['today','students','money','access','log']);
const LEGACY_TABS={overview:'today',payments:'today',proofs:'today',finance:'money',statement:'money',accounts:'access',settings:'access',password_resets:'access',audit:'log'};
const LEGACY_VIEWS={statement:'statement',settings:'permissions',password_resets:'resets',accounts:'accounts',proofs:'proofs'};
const SUBVIEWS={today:['queue','proofs'],money:['finance','statement'],access:['accounts','permissions','resets','mail']};
const SUBVIEW_LABELS={queue:'Overview',proofs:'Payment proofs',finance:'Rounds and payments',statement:'Statement',accounts:'Accounts',permissions:'Permissions',resets:'Reset requests',mail:'Mail'};
const DESTINATION_LABELS={today:'Overview',students:'Students',money:'Money',access:'Access',log:'Log'};
const FINANCE_PERMISSIONS=['record_payments','create_deposit_rounds','waive_late_fees','reverse_payments','view_financial_records'];
function canAccessSubview(tab,view){
 if(tab==='today')return view==='queue'||(!impersonation&&(profile.role==='super_admin'||permissionCache.view_proofs===true));
 if(tab==='money')return view==='statement'?(profile.role==='super_admin'||permissionCache.view_financial_records===true):(profile.role==='super_admin'||FINANCE_PERMISSIONS.some(k=>permissionCache[k]));
 if(tab==='access'){
  if(view==='accounts')return profile.role==='super_admin'||permissionCache.delete_committee_accounts===true||permissionCache.manage_committee_accounts===true;
  if(view==='permissions')return profile.role==='super_admin';
  if(view==='mail')return profile.role==='super_admin'||permissionCache.manage_committee_accounts===true;
  return profile.role==='super_admin'||permissionCache.manage_password_reset_requests===true;
 }
 return false;
}
function canAccessTab(tab){
 if(!ROUTE_TABS.has(tab)||!profile)return false;
 if(tab==='today')return true;
 if(impersonation)return false;
 if(profile.role==='student')return false;
 if(tab==='students')return profile.role==='super_admin'||permissionCache.view_students===true;
 if(tab==='log')return profile.role==='super_admin';
 return SUBVIEWS[tab].some(view=>canAccessSubview(tab,view));
}
function activeSubView(){
 const views=SUBVIEWS[activeTab];if(!views)return null;
 const requested=routeParams.get('view');
 if(requested&&views.includes(requested)&&canAccessSubview(activeTab,requested))return requested;
 return views.find(view=>canAccessSubview(activeTab,view))||null;
}
function readRecoveryTokenHash(){
 const raw=(window.location.hash||'').slice(1),split=raw.indexOf('?');
 if((split<0?raw:raw.slice(0,split))!=='reset-password')return null;
 return new URLSearchParams(split<0?'':raw.slice(split+1)).get('token_hash');
}
function readRoute(){
 const raw=(window.location.hash||'').slice(1).replace(new RegExp('^/'),'');
 const split=raw.indexOf('?');
 const requested=(split<0?raw:raw.slice(0,split)).trim().toLowerCase();
 routeParams=new URLSearchParams(split<0?'':raw.slice(split+1));
 if(LEGACY_TABS[requested]){
  if(LEGACY_VIEWS[requested]&&!routeParams.get('view'))routeParams.set('view',LEGACY_VIEWS[requested]);
  activeTab=LEGACY_TABS[requested];
 }else{
  activeTab=ROUTE_TABS.has(requested)?requested:'today';
 }
 paymentIntent=routeParams.get('obligation');
 currentStudentDetail=null;
 const view=activeSubView();
 if(view)routeParams.set('view',view);else routeParams.delete('view');
 return activeTab;
}
function routeHash(tab=activeTab,params=routeParams){const query=params.toString();return '#'+tab+(query?'?'+query:'');}
function writeRoute({replace=false}={}){
 const hash=routeHash();if(window.location.hash===hash)return false;
 if(replace)history.replaceState(null,'',hash);else window.location.hash=hash;
 return true;
}
function navigateRoute(tab,updates={},options={}){
 const params=tab===activeTab?new URLSearchParams(routeParams):new URLSearchParams();
 for(const [key,value] of Object.entries(updates)){if(value===null||value===undefined||value==='')params.delete(key);else params.set(key,String(value));}
 activeTab=tab;routeParams=params;paymentIntent=params.get('obligation');
 const changed=writeRoute(options);if(!changed)loadTab();
}
function setRouteParam(key,value,{replace=true}={}){if(value===null||value===undefined||value==='')routeParams.delete(key);else routeParams.set(key,String(value));writeRoute({replace});}
function restoreRoute(){
 readRoute();
 if(!canAccessTab(activeTab)){activeTab='today';routeParams=new URLSearchParams();paymentIntent=null;writeRoute({replace:true});return;}
 if(profile&&profile.role==='student'){routeParams=new URLSearchParams();writeRoute({replace:true});return;}
 if(activeTab!=='students')routeParams.delete('student');
 writeRoute({replace:true});
}
window.addEventListener('hashchange',()=>{
 const recoveryToken=readRecoveryTokenHash();
 if(recoveryToken){pendingRecoveryTokenHash=recoveryToken;recoveryLinkScreen();return;}
 if(!profile||!session||profile.must_change_password)return;
 restoreRoute();loadTab();
});

function plainError(e){
 const raw=String((e&&e.message)||e||'');
 if(/permission denied|not authorized|insufficient privilege|row-level security|violates row-level/i.test(raw))return 'You do not have access to this yet. A super admin can give you access.';
 if(/failed to fetch|networkerror|load failed|network request failed/i.test(raw))return 'The portal could not be reached. Check your connection and try again.';
 if(/duplicate key|already exists|unique constraint/i.test(raw))return 'That already exists.';
 if(/violates|constraint|invalid input syntax|out of range/i.test(raw))return 'That change was not allowed. Check the details and try again.';
 if(/jwt|session|token/i.test(raw))return 'Your session ended. Please sign in again.';
 return 'Something went wrong. Please refresh and try again.';
}
function plainMessage(message){
 const raw=String(message||'').trim(); const m=raw.toLowerCase();
 if(!raw)return 'That did not work. Try again.';
 if(m.includes('invalid login credentials')||m.includes('invalid credentials'))return 'That email and password do not match. Check both and try again.';
 if(m.includes('role must be'))return 'That account type is not one this portal uses. Pick Committee member or Student.';
 if(m.includes('duplicate key')||m.includes('already registered')||m.includes('already been registered'))return 'An account with that email address already exists.';
 if(m.includes('row-level security')||m.includes('permission denied')||m.includes('not authorized')||m.includes('insufficient'))return 'Your account is not allowed to do that. Ask a Super Admin.';
 if(m.includes('jwt')||m.includes('session')&&m.includes('expired'))return 'You have been signed out. Sign in again to continue.';
 if(m.includes('violates')||m.includes('constraint')||m.includes('null value')||m.includes('syntax error')||m.includes('pgrst')||m.includes('postgres')||m.includes('rpc')||m.includes('failed to fetch')||m.includes('networkerror'))return 'That did not save. Check the details and try again.';
 return raw;
}
async function loadZipLibrary(){if(window.JSZip)return window.JSZip;const sources=['./src/vendor/jszip.min.js','https://cdn.jsdelivr.net/npm/jszip@3.10.1/dist/jszip.min.js'];for(const src of sources){const ok=await new Promise(resolve=>{const el=document.createElement('script');el.src=src;el.onload=()=>resolve(!!window.JSZip);el.onerror=()=>resolve(false);document.head.appendChild(el);});if(ok)return window.JSZip;}return null;}
function toast(message, kind='ok') { const el=$('#toast'); if(!el) return; message=plainMessage(message); el.textContent=message; el.className=`toast show ${kind}`; setTimeout(()=>el.classList.remove('show'),3200); }
function portalDialogRoot(){let root=$('#portal-dialog-root');if(!root){root=document.createElement('div');root.id='portal-dialog-root';document.body.appendChild(root);}return root;}
function showPortalDialog({title,description='',fields=[],submitLabel='Save',cancelLabel='Cancel',danger=false}){
 return new Promise(resolve=>{
  const root=portalDialogRoot(),fieldId=i=>`portal-dialog-field-${i}`;
  root.innerHTML=`<div class="modal-backdrop" data-dialog-backdrop><form class="modal" role="dialog" aria-modal="true" aria-labelledby="portal-dialog-title" id="portal-dialog-form"><div class="panel-head"><div><span class="eyebrow">CDLS PROM 2027</span><h3 id="portal-dialog-title">${esc(title)}</h3></div><button class="close-detail" type="button" id="portal-dialog-close" aria-label="Close">${uiIcon('close')}</button></div>${description?`<p class="muted-text">${esc(description)}</p>`:''}${fields.map((f,i)=>`<label for="${fieldId(i)}">${esc(f.label)}</label><input id="${fieldId(i)}" name="${esc(f.name)}" type="${esc(f.type||'text')}" value="${esc(f.value??'')}" placeholder="${esc(f.placeholder||'')}" ${f.required===false?'':'required'} ${f.min!==undefined?`min="${esc(f.min)}"`:''} ${f.max!==undefined?`max="${esc(f.max)}"`:''} ${f.step!==undefined?`step="${esc(f.step)}"`:''}>${typeof f.hint==='function'?`<p class="muted-text" id="portal-dialog-hint-${i}" ${f.hint(f.value??'')?'':'hidden'}>${esc(f.hint(f.value??''))}</p>`:''}`).join('')}<div class="modal-actions"><button class="small-button" type="button" id="portal-dialog-cancel">${esc(cancelLabel)}</button><button class="${danger?'danger-button':'primary'}" type="submit">${esc(submitLabel)}</button></div></form></div>`;
  const finish=value=>{root.innerHTML='';document.removeEventListener('keydown',onKey);resolve(value);};
  const onKey=e=>{if(e.key==='Escape'&&root.innerHTML)finish(null);};document.addEventListener('keydown',onKey);
  fields.forEach((f,i)=>{if(typeof f.hint!=='function')return;const input=$(`#${fieldId(i)}`,root),hint=$(`#portal-dialog-hint-${i}`,root);const updateHint=()=>{const message=f.hint(input.value);hint.textContent=message;hint.hidden=!message;};input.addEventListener('input',updateHint);input.addEventListener('change',updateHint);});
  $('#portal-dialog-close').onclick=()=>finish(null);$('#portal-dialog-cancel').onclick=()=>finish(null);
  $('[data-dialog-backdrop]',root).onclick=e=>{if(e.target===e.currentTarget)finish(null);};
  $('#portal-dialog-form').onsubmit=e=>{e.preventDefault();finish(Object.fromEntries(fields.map((f,i)=>{const el=$(`#${fieldId(i)}`,root);const raw=el.value;return [f.name,String(f.type||'')==='date'?(isoFromDdmm(raw)||raw):raw];})));};
  root.querySelector('input')?.focus();
 });
}
function showRoundAudienceDialog({title,description='',students,selectedIds=[],mode='all'}){
 return new Promise(resolve=>{
  const root=portalDialogRoot(),selected=new Set(selectedIds);
  const rows=students.map(st=>`<label class="round-audience-option"><input type="checkbox" data-round-audience-student value="${st.student_id}" ${selected.has(st.student_id)?'checked':''}><span><b>${esc(st.full_name||st.student_number||'Student')}</b><small>${esc(st.student_number||'')}${st.is_active?'':' · Inactive'}</small></span></label>`).join('');
  root.innerHTML=`<div class="modal-backdrop" data-round-audience-backdrop><form class="modal" role="dialog" aria-modal="true" id="round-audience-form"><div class="panel-head"><div><span class="eyebrow">DEPOSIT ROUND</span><h3>${esc(title)}</h3></div><button class="close-detail" type="button" id="round-audience-close" aria-label="Close">${uiIcon('close')}</button></div>${description?`<p class="muted-text">${esc(description)}</p>`:''}<label for="round-audience-mode">Who is this round for?</label><select id="round-audience-mode"><option value="all" ${mode==='all'?'selected':''}>Everyone (all active students)</option><option value="selected" ${mode==='selected'?'selected':''}>Selected students</option></select><p class="muted-text">Current audience members</p><div id="round-audience-students" class="round-audience-list">${rows||'<p class="muted-text">No active students available.</p>'}</div><label for="round-audience-reason">Reason for audience change</label><input id="round-audience-reason" required placeholder="Why is the round audience changing?"><div class="modal-actions"><button class="small-button" type="button" id="round-audience-cancel">Cancel</button><button class="primary" type="submit">Save audience</button></div></form></div>`;
  const finish=value=>{root.innerHTML='';document.removeEventListener('keydown',onKey);resolve(value);};
  const onKey=e=>{if(e.key==='Escape'&&root.innerHTML)finish(null);};document.addEventListener('keydown',onKey);
  const modeSelect=$('#round-audience-mode',root),list=$('#round-audience-students',root);
  const syncAudienceControls=()=>{root.querySelectorAll('[data-round-audience-student]').forEach(input=>input.disabled=modeSelect.value==='all');};modeSelect.onchange=syncAudienceControls;syncAudienceControls();
  $('#round-audience-close',root).onclick=()=>finish(null);$('#round-audience-cancel',root).onclick=()=>finish(null);
  $('[data-round-audience-backdrop]',root).onclick=e=>{if(e.target===e.currentTarget)finish(null);};
  $('#round-audience-form',root).onsubmit=e=>{e.preventDefault();const studentIds=[...root.querySelectorAll('[data-round-audience-student]:checked')].map(x=>x.value);if(modeSelect.value==='selected'&&!studentIds.length){toast('Select at least one student for this round.','error');return;}const reason=$('#round-audience-reason',root).value.trim();if(!reason){toast('A reason is required.','error');return;}finish({audience_mode:modeSelect.value,student_ids:studentIds,reason});};
  $('#round-audience-reason',root).focus();
 });
}
function showPortalMessage({title,content,copyText=null,copyLabel='Copy'}){
 return new Promise(resolve=>{const root=portalDialogRoot();root.innerHTML=`<div class="modal-backdrop"><div class="modal" role="dialog" aria-modal="true" aria-labelledby="portal-message-title"><div class="panel-head"><div><span class="eyebrow">CDLS PROM 2027</span><h3 id="portal-message-title">${esc(title)}</h3></div></div>${content}<div class="modal-actions">${copyText!==null?`<button class="small-button" id="portal-message-copy">${esc(copyLabel)}</button>`:''}<button class="primary" id="portal-message-done">Done</button></div></div></div>`;$('#portal-message-done').onclick=()=>{root.innerHTML='';resolve();};if(copyText!==null)$('#portal-message-copy').onclick=async()=>{try{await navigator.clipboard.writeText(copyText);toast('Copied to clipboard.');}catch{toast('Clipboard access was unavailable.','error');}};});
}

async function endOpenImpersonationSessions(adminUserId){
 if(!adminUserId)return;
 try{
  const {data:sessions,error}=await supabase.from('impersonation_sessions').select('id').eq('admin_user_id',adminUserId).is('ended_at',null);
  if(error)throw error;
  for(const row of sessions||[]){
   try{
    const {error:endError}=await supabase.rpc('end_student_impersonation',{p_session_id:row.id});
    if(endError)throw endError;
   }catch(error){console.warn('Unable to close an open impersonation session.',error);}
  }
 }catch(error){console.warn('Unable to check for open impersonation sessions.',error);}
}
function button(label, attrs='') { return `<button ${attrs}>${label}</button>`; }
function shell(content) {
 if(profile?.role==='student'){
  app.innerHTML=`<div class="student-shell"><header class="student-top"><div class="brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="student-top-actions"><span class="student-top-name">${esc(profile?.full_name||'')}</span><button class="small-button" id="signout" type="button">Sign out</button></div></header><main class="student-main"><section class="content">${content}</section></main></div><div id="toast" class="toast"></div>`;
  $('#signout').onclick=async()=>{await endOpenImpersonationSessions(profile?.id);impersonation=null;student=null;await supabase.auth.signOut();};
  return;
 }
 app.innerHTML=`<div class="layout"><aside class="sidebar"><div class="brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="side-label">WORKSPACE</div><nav id="nav"></nav></aside><main class="main"><header class="topbar"><div><span class="eyebrow">${({overview:'OVERVIEW',students:'STUDENTS',money:'MONEY',access:'ACCESS',log:'LOG'})[activeTab]||'WORKSPACE'}</span><h1 id="page-title">${activeTab==='overview'?'Overview':titleCase(activeTab)}</h1></div><div class="top-actions"><span class="status-pill"><i></i> Secure portal</span><div class="avatar-menu-wrap"><button class="top-avatar" id="avatar-menu-trigger" aria-label="Account menu" aria-expanded="false">${esc((profile?.full_name||'U').slice(0,1).toUpperCase())}</button><div class="avatar-menu" id="avatar-menu" hidden><div class="avatar-menu-user"><b>${esc(profile?.full_name||'User')}</b><small>${esc(session?.user?.email||'')}</small></div><button class="avatar-menu-signout" id="signout">Sign out</button></div></div></div></header><div id="subnav" class="subnav" hidden></div><section class="content">${content}</section></main></div><div id="toast" class="toast"></div>`;
 const signOutPortal=async()=>{await endOpenImpersonationSessions(profile?.id);impersonation=null;student=null;await supabase.auth.signOut();};
 const trigger=$('#avatar-menu-trigger'),menu=$('#avatar-menu');
 trigger.onclick=()=>{const open=menu.hidden;menu.hidden=!open;trigger.setAttribute('aria-expanded',String(open));};
 $('#signout').onclick=signOutPortal;
 document.addEventListener('click',ev=>{if(!ev.target.closest('.avatar-menu-wrap')){menu.hidden=true;trigger.setAttribute('aria-expanded','false');}});
 renderNav();
}
function titleCase(s){return s.split('_').map(x=>x[0]?.toUpperCase()+x.slice(1)).join(' ')}
function uiIcon(name){
 const paths={overview:'<rect x="3" y="3" width="8" height="8" rx="2"/><rect x="13" y="3" width="8" height="5" rx="2"/><rect x="13" y="10" width="8" height="11" rx="2"/><rect x="3" y="13" width="8" height="8" rx="2"/>',payments:'<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 10h18M7 15h4"/>',students:'<path d="M16 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2"/><circle cx="10" cy="7" r="4"/><path d="M20 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75"/>',proofs:'<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6M8 13h8M8 17h8"/>',finance:'<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9h10M7 13h3M7 17h7"/>',accounts:'<circle cx="9" cy="8" r="3"/><path d="M3 21v-2a6 6 0 0 1 12 0v2M19 8v6M16 11h6"/>',settings:'<circle cx="12" cy="12" r="3"/><path d="m19 15 2 1-2 4-2-1-2 1v2h-5v-2l-2-1-2 1-2-4 2-1v-2l-2-1 2-4 2 1 2-1V6h5v2l2 1 2-1 2 4-2 1z"/>',audit:'<path d="M3 12a9 9 0 1 0 3-6.7L3 8"/><path d="M3 3v5h5"/>',close:'<path d="m18 6-12 12M6 6l12 12"/>',externalLink:'<path d="M14 3h7v7M10 14 21 3"/><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/>',chevronRight:'<path d="m9 18 6-6-6-6"/>','arrow-right':'<path d="M5 12h14M13 6l6 6-6 6"/>','corner-down-right':'<path d="M4 4v8a4 4 0 0 0 4 4h8m-4-4 4 4-4 4"/>'};
 return `<svg class="ui-icon" viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths[name]||paths.overview}</svg>`;
}
const openGroups=new Set();
let lastNavTab=null;
function renderNav(){
 const nav=$('#nav');if(!nav)return;
 if(activeTab!==lastNavTab){openGroups.add(activeTab);lastNavTab=activeTab;}
 const items=[['today','overview','Overview'],['students','students','Students'],['money','finance','Money'],['access','settings','Access'],['log','audit','Log']];
 const rows=[];
 items.filter(([id])=>canAccessTab(id)).forEach(([id,ico,label])=>{
  const views=(SUBVIEWS[id]||[]).filter(view=>canAccessSubview(id,view));
  const active=activeTab===id;
  if(views.length<2){rows.push(`<button class="nav-item ${active?'active':''}" data-tab="${id}">${uiIcon(ico)}<span>${label}</span></button>`);return;}
  const open=openGroups.has(id);
  const current=active?activeSubView():null;
  rows.push(`<div class="nav-group">${`<div class="nav-row"><button class="nav-item ${active?'active':''}" data-tab="${id}">${uiIcon(ico)}<span>${label}</span></button><button class="nav-arrow ${open?'is-open':''}" type="button" data-toggle-group="${id}" aria-expanded="${open}" aria-label="${open?'Collapse':'Expand'} ${label}">${uiIcon('chevronRight')}</button></div>`}<div class="nav-children"${open?'':' hidden'}>${views.map(view=>`<button class="nav-child ${active&&current===view?'active':''}" type="button" data-tab="${id}" data-view="${view}">${SUBVIEW_LABELS[view]||titleCase(view)}</button>`).join('')}</div></div>`);
 });
 nav.innerHTML=rows.join('');
 nav.querySelectorAll('.nav-item[data-tab]').forEach(b=>b.onclick=()=>navigateRoute(b.dataset.tab));
 nav.querySelectorAll('.nav-child').forEach(b=>b.onclick=()=>navigateRoute(b.dataset.tab,{view:b.dataset.view}));
 nav.querySelectorAll('[data-toggle-group]').forEach(b=>b.onclick=event=>{event.stopPropagation();const id=b.dataset.toggleGroup;if(openGroups.has(id))openGroups.delete(id);else openGroups.add(id);renderNav();});
 renderSubnav();
}
function renderSubnav(){
 const host=$('#subnav');if(!host)return;
 const views=SUBVIEWS[activeTab]||[];
 const allowed=views.filter(view=>canAccessSubview(activeTab,view));
 if(allowed.length<2){host.hidden=true;host.innerHTML='';return;}
 const current=activeSubView();
 host.hidden=false;
 host.innerHTML=allowed.map(view=>`<button class="subnav-item ${current===view?'active':''}" data-view="${view}" type="button">${SUBVIEW_LABELS[view]||titleCase(view)}</button>`).join('');
 host.querySelectorAll('[data-view]').forEach(b=>b.onclick=()=>navigateRoute(activeTab,{view:b.dataset.view}));
}

function loginScreen(message=''){
  app.innerHTML=`<div class="login-wrap"><div class="login-card"><div class="brand login-brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="login-copy"><span class="eyebrow">PAYMENT PORTAL</span><h1>Your prom.<br><em>Your account.</em></h1><p>Sign in to see what you owe, when it is due, and what you have paid.</p></div><form id="login-form"><label>Email address</label><input id="email" type="email" autocomplete="username" placeholder="you@example.com" required><label>Password</label><input id="password" type="password" autocomplete="current-password" placeholder="Enter your password" required><div class="form-error">${esc(message)}</div><button class="primary wide" type="submit">Sign in ${uiIcon('arrow-right')}</button></form><button type="button" class="small-button" id="open-password-reset-request">Can’t access your account?</button><div class="login-foot">Need access? Contact the Prom committee administrator.</div></div><div class="login-aside"><div class="orb orb-one"></div><div class="orb orb-two"></div><div class="aside-copy"><span>ONE CLASS. ONE NIGHT.</span><h2>Make it<br>count.</h2><p>All your Prom 2027 payments, in one place.</p></div><div class="aside-bottom">COLLEGE DE LA SALLE · 2027</div></div></div>`;
  $('#login-form').onsubmit=async e=>{e.preventDefault();const btn=e.submitter;btn.disabled=true;btn.textContent='Signing in…';const {error}=await supabase.auth.signInWithPassword({email:$('#email').value.trim(),password:$('#password').value});if(error){const m=String(error.message||'').toLowerCase();loginScreen(m.includes('invalid login credentials')||m.includes('invalid credentials')?'That email and password do not match. Check both and try again.':m.includes('email not confirmed')?'This account has not been activated yet. Ask the committee to reset the password.':m.includes('rate limit')||m.includes('too many')?'Too many tries just now. Wait a minute and try again.':'Signing in did not work just now. Try again in a moment.');return;}await loadUser();};
  $('#open-password-reset-request').onclick=()=>studentPasswordResetRequestScreen();
}
function studentPasswordResetRequestScreen(message='',state='form'){
 const body=state==='form'?`<form id='student-password-reset-request-form'><label>Registered email</label><input id='reset-request-email' type='email' maxlength='320' autocomplete='email' required placeholder='Enter the email registered to your account'><div class='form-error'>${esc(message)}</div><button class='primary wide' type='submit'>Send me a reset link ${uiIcon('arrow-right')}</button></form>`:`<div class='notice'>${esc(message)}</div><button class='primary wide' id='reset-request-back'>Back to sign in</button>`;
 app.innerHTML=`<div class='login-wrap'><div class='login-card'><div class='brand login-brand'><div class='brand-mark'>P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class='login-copy'><span class='eyebrow'>ACCOUNT ACCESS</span><h1>Can't get<br><em>into your account?</em></h1><p>Enter the email on your account. If it matches an account, a link to choose a new password goes to that address.</p></div>${body}<div class='login-foot'><button type='button' class='text-button' id='reset-back-to-signin'>Back to sign in</button> Nothing is sent if the address is not on an account.</div></div><div class='login-aside'><div class='aside-copy'><span>CDLS PROM 2027</span><h2>Secure<br>your account.</h2><p>Check the inbox and the spam folder.</p></div><div class='aside-bottom'>COLLEGE DE LA SALLE · 2027</div></div></div>`;
 $('#reset-back-to-signin').onclick=()=>loginScreen();
 if(state!=='form'){$('#reset-request-back').onclick=()=>loginScreen();return;}
 $('#student-password-reset-request-form').onsubmit=async e=>{
 e.preventDefault();const button=e.submitter;button.disabled=true;button.textContent='Sending…';
 const email=String($('#reset-request-email').value||'').trim();
 let message='If that email is on an account, a reset link is on its way. Check the inbox and the spam folder.';
 try{
  const {data,error}=await supabase.functions.invoke('student-password-reset',{body:{email}});
  if(data&&typeof data.message==='string'&&data.message.trim())message=data.message;
  if(error)console.error('password reset request failed',error.message);
 }catch(error){console.error('password reset request failed',error);}
 studentPasswordResetRequestScreen(message,'complete');
};
}
function recoveryLinkScreen(message=''){
 app.innerHTML='<div class="login-wrap"><div class="login-card"><div class="brand login-brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="login-copy"><span class="eyebrow">ACCOUNT SECURITY</span><h1>Reset your<br><em>password.</em></h1><p>Continue to verify the link from your email, then choose your own new password.</p></div><div class="form-error">'+esc(message)+'</div><button class="primary wide" id="continue-reset">Continue '+uiIcon('arrow-right')+'</button><div class="login-foot"><button type="button" class="text-button" id="recovery-back-to-signin">Back to sign in</button> The link expires automatically and can only be redeemed once.</div></div><div class="login-aside"><div class="aside-copy"><span>CDLS PROM 2027</span><h2>Secure<br>your account.</h2><p>Choose a password only you know.</p></div><div class="aside-bottom">COLLEGE DE LA SALLE · 2027</div></div></div>';
 $('#recovery-back-to-signin').onclick=()=>{pendingRecoveryTokenHash=null;history.replaceState(null,'',window.location.pathname+window.location.search);loginScreen();};
 $('#continue-reset').onclick=async()=>{
  const tokenHash=pendingRecoveryTokenHash;
  if(!tokenHash){recoveryLinkScreen('This reset link is missing its verification token. Ask the administrator for a new link.');return;}
  lastResetTokenHash=tokenHash;
  const button=$('#continue-reset');button.disabled=true;button.textContent='Verifying link…';
  const {data,error}=await supabase.auth.verifyOtp({token_hash:tokenHash,type:'recovery'});
  if(error||!data?.session){pendingRecoveryTokenHash=null;history.replaceState(null,'',window.location.pathname+window.location.search);recoveryLinkScreen('This reset link is expired, invalid, or already used. Ask the administrator to generate a new one.');return;}
  pendingRecoveryTokenHash=null;history.replaceState(null,'',window.location.pathname+window.location.search);
  // A link that verified is a password change, whatever the account says. A
  // recovery token signs the person in, so the session it creates must not be
  // usable until a new password is set here.
  recoveryNeedsNewPassword=true;
  await loadUser();
 };
}
function passwordChangeScreen(message='',mode=''){
 app.innerHTML=`<div class="login-wrap"><div class="login-card"><div class="brand login-brand"><div class="brand-mark">P</div><div><b>CDLS PROM</b><small>CLASS OF 2027</small></div></div><div class="login-copy"><span class="eyebrow">ACCOUNT SECURITY</span><h1>Set your<br><em>new password.</em></h1><p>${esc(mode==='reset'?'Your reset link is verified. Choose a new password to finish; it becomes your sign-in password.':'For account security, choose a new password before entering the portal.')}</p></div><form id="password-form"><label>New password</label><input id="new-password" type="password" minlength="10" autocomplete="new-password" placeholder="At least 10 characters" required><p class="field-hint">Ten characters or more. A short phrase you will remember is safer than one scrambled word.</p><label>Confirm new password</label><input id="confirm-password" type="password" minlength="10" autocomplete="new-password" placeholder="Enter it again" required><div class="form-error">${esc(message)}</div><button class="primary wide" type="submit">Update password ${uiIcon('arrow-right')}</button></form><div class="login-foot">Your new password will replace your previous sign-in password. <button type="button" class="text-button" id="password-signout">Sign out</button></div></div><div class="login-aside"><div class="aside-copy"><span>CDLS PROM 2027</span><h2>Secure<br>your account.</h2><p>One quick step before you continue.</p></div><div class="aside-bottom">COLLEGE DE LA SALLE · 2027</div></div></div>`;
 $('#password-form').onsubmit=async e=>{e.preventDefault();const next=$('#new-password').value;const confirm=$('#confirm-password').value;if(next.length<10){passwordChangeScreen('Use at least 10 characters.');return;}if(next!==confirm){passwordChangeScreen('The passwords do not match.');return;}const b=e.submitter;b.disabled=true;b.textContent='Updating…';const {error}=await supabase.auth.updateUser({password:next});if(error){passwordChangeScreen(error.message);return;}
 if(lastResetTokenHash){const {error:markError}=await supabase.rpc('mark_password_reset_redeemed',{p_token_hash:lastResetTokenHash});if(markError)console.error('could not record the redeemed reset link',markError.message);lastResetTokenHash=null;}
 const {error:completeError}=await supabase.rpc('complete_password_change');if(completeError){passwordChangeScreen(completeError.message);return;}toast('Password updated.');await loadUser();};
 $('#password-signout').onclick=async()=>{await supabase.auth.signOut();profile=null;session=null;loginScreen();};
}

async function refreshPermissions(){
 permissionCache={};if(!profile)return;if(profile.role==='super_admin'){['view_students','view_proofs','view_financial_records','record_payments','create_deposit_rounds','waive_late_fees','reverse_payments','approve_proofs','reject_proofs','view_reports','edit_payment_schedule','delete_deposit_rounds','refund_student_credit','edit_extra_charge_amount','remove_student_obligations','delete_students','delete_committee_accounts','export_financial_data'].forEach(k=>permissionCache[k]=true);return;}
 const keys=['view_students','view_proofs','view_financial_records','record_payments','create_deposit_rounds','waive_late_fees','reverse_payments','approve_proofs','reject_proofs','view_reports','edit_payment_schedule','delete_deposit_rounds','refund_student_credit','edit_extra_charge_amount','remove_student_obligations','delete_students','delete_committee_accounts','export_financial_data'];
 const values=await Promise.all(keys.map(async k=>{const {data}=await supabase.rpc('has_permission',{required_permission:k});return [k,data===true];}));permissionCache=Object.fromEntries(values);
}
async function loadUser(){
  if(pendingRecoveryTokenHash){recoveryLinkScreen();return;}
  const {data:{session:s}}=await supabase.auth.getSession();session=s;
  if(!session){loginScreen();return;}
  const {data:p,error}=await supabase.from('profiles').select('*').eq('id',session.user.id).maybeSingle();
  if(error||!p||!p.is_active){await supabase.auth.signOut();loginScreen(error?.message||'This account has been deactivated. Contact the Super Admin.');return;}
  profile=p;
  if(recoveryNeedsNewPassword){recoveryNeedsNewPassword=false;passwordChangeScreen('','reset');return;}
  if(profile.must_change_password){passwordChangeScreen();return;}
  if(profile.role==='student'){
    student=null;studentMaintenanceEnabled=false;
  } else if(profile.role==='super_admin'){
    impersonation=null;student=null;
    await endOpenImpersonationSessions(profile.id);
  }
  await refreshPermissions();restoreRoute();shell('');await loadTab();
}
let loadToken=0;
let activeRender=Promise.resolve();
async function loadTab(){
  const token=++loadToken;
  const previous=activeRender;
  const current=(async()=>{
    await previous.catch(()=>{});
    if(token!==loadToken)return;
    await renderRoute();
  })();
  activeRender=current;
  return current;
}
async function renderRoute(){
  document.body.classList.remove('student-maintenance-mode');
  renderNav();renderSubnav();const pageTitle=$('#page-title');if(pageTitle)pageTitle.textContent=DESTINATION_LABELS[activeTab]||titleCase(activeTab);const pageKicker=$('.topbar .eyebrow');if(pageKicker)pageKicker.textContent=({overview:'OVERVIEW',students:'STUDENTS',money:'MONEY',access:'ACCESS',log:'LOG'})[activeTab]||'WORKSPACE';
  $('.content').innerHTML='<div class="loading-line">Loading your workspace…</div>';
  try{
    if(profile?.role==='student'){
      const {data:maintenance,error}=await supabase.from('settings').select('setting_value').eq('setting_key','student_portal_maintenance').maybeSingle();
      if(error)throw error;
      studentMaintenanceEnabled=maintenance?.setting_value===true;
      if(studentMaintenanceEnabled){studentMaintenanceScreen();return;}
      if(!student){
        const {data:st,error:studentError}=await supabase.from('students').select('*').eq('profile_id',profile.id).maybeSingle();
        if(studentError)throw studentError;
        student=st;
        if(!student){await supabase.auth.signOut();loginScreen('Your student record has not been linked yet. Please contact the committee.');return;}
      }
    }
    if(impersonation){
      const {data:maintenance,error}=await supabase.from('settings').select('setting_value').eq('setting_key','student_portal_maintenance').maybeSingle();
      if(error)throw error;
      if(maintenance?.setting_value===true){studentMaintenanceScreen();return;}
      await impersonatedStudentTab();return;
    }
    if(profile?.role==='student'){await studentHome();return;}
    const subview=activeSubView();
    if(activeTab==='today'){if(subview==='proofs')await proofsPage();else await todayPage();}
    else if(activeTab==='students') await studentsPage();
    else if(activeTab==='money'){if(subview==='statement')await statementPage();else await financePage();}
    else if(activeTab==='access'){
      if(subview==='permissions')await settingsPage();
      else if(subview==='mail')await mailPage();
      else if(subview==='resets')await passwordResetRequestsPage();
      else await accountsPage('committee');
    }
    else if(activeTab==='log') await auditPage();
  }catch(e){
    let liveSession=null;
    try{({data:{session:liveSession}}=await supabase.auth.getSession());}catch{}
    if(!liveSession){session=null;profile=null;loginScreen('Your session ended. Please sign in again.');return;}
    if(profile?.role==='student'){$('.content').innerHTML='<div class="empty-state"><b>Something went wrong loading your page</b><p>Please refresh. If it keeps happening, contact the committee.</p></div>';return;}
    const plain=plainError(e);
    if(/access/i.test(plain)){$('.content').innerHTML=`<div class="empty-state"><b>You do not have access to this section</b><p>A super admin can give you access if you need it.</p></div>`;return;}
    $('.content').innerHTML=`<div class="empty-state"><b>Could not load this section</b><p>${esc(plain)}</p></div>`;
  }
}
function obligationBalances(obligations,allocations,ledger){
  const byId=new Map((ledger||[]).filter(e=>e.type==='obligation'&&e.obligation_id).map(e=>[e.obligation_id,e]));
  return obligations.map(ob=>{
    const canonical=byId.get(ob.id);
    const paid=allocations.filter(x=>x.obligation_id===ob.id).reduce((s,x)=>s+Number(x.amount_minor||0),0);
    if(!canonical){
      // The ledger row for this obligation is missing. Show the obligation from
      // its own amount and its allocations rather than blanking the whole page,
      // and mark it so the caller can say the cross-check did not happen.
      const amount=Number(ob.amount_minor||0);
      return {...ob,paid,waived:0,remaining:Math.max(0,amount-paid),net_obligation_minor:Math.max(0,amount-paid),ledger_missing:true};
    }
    return {...ob,paid,waived:Number(canonical.net_waived_minor||0),remaining:Number(canonical.remaining_minor||0),net_obligation_minor:Number(canonical.net_obligation_minor||0)};
  });
}
function orderedObligations(obligations){
  const byParent=new Map();
  for(const ob of obligations) if(ob.obligation_type==='late_fee'&&ob.parent_obligation_id){
    if(!byParent.has(ob.parent_obligation_id)) byParent.set(ob.parent_obligation_id,[]);
    byParent.get(ob.parent_obligation_id).push(ob);
  }
  const parents=obligations.filter(ob=>ob.obligation_type==='instalment').sort((a,b)=>String(a.due_at).localeCompare(String(b.due_at)));
  const rows=parents.flatMap(parent=>[parent,...(byParent.get(parent.id)||[]).map(fee=>({...fee,is_nested_fee:true,parent_description:parent.description}))]);
  const included=new Set(rows.map(x=>x.id));
  return [...rows,...obligations.filter(ob=>!included.has(ob.id)&&ob.obligation_type!=='late_fee')];
}
function activeWaiverAmount(waivers=[]){return waivers.reduce((sum,w)=>sum+Math.max(0,Number(w.waiver?.amount_minor||0)-(w.reinstatements||[]).reduce((n,r)=>n+Number(r.amount_minor||0),0)),0);}
function waivableLateFeeAmount(item){return Math.max(0,Number(item.obligation?.amount_minor||0)-activeWaiverAmount(item.waivers||[]));}
function waiverStateLine(waivers=[]){
 const waived=waivers.reduce((sum,w)=>sum+Number(w.waiver?.amount_minor||0),0);
 const reinstated=waivers.reduce((sum,w)=>sum+(w.reinstatements||[]).reduce((n,r)=>n+Number(r.amount_minor||0),0),0);
 if(!waived)return '';
 if(reinstated<=0)return 'Waived '+money(waived);
 if(waived-reinstated<=0)return 'Waived '+money(waived)+', then reinstated';
 return 'Waived '+money(waived)+', '+money(reinstated)+' reinstated';
}
function waiverDialogDescription(button){const outstanding=Number(button.dataset.outstanding||0),waivable=Number(button.dataset.waivable||0);return outstanding===0?`This late fee is already paid. Waiving it turns the money back into credit for the student. You can waive up to ${money(waivable)}.`:`This late fee still has ${money(outstanding)} owed. You can waive up to ${money(waivable)}.`;}
function dossierDescendantIds(items,rootId){
 const found=new Set([rootId]);let changed=true;
 while(changed){changed=false;for(const item of items){const ob=item.obligation;if(ob?.parent_obligation_id&&found.has(ob.parent_obligation_id)&&!found.has(ob.id)){found.add(ob.id);changed=true;}}}
 found.delete(rootId);return [...found];
}
function orderedDossierObligations(items){
  const byParent=new Map();
  for(const item of items) if(item.obligation?.obligation_type==='late_fee'&&item.obligation.parent_obligation_id){
    const parent=item.obligation.parent_obligation_id;
    if(!byParent.has(parent)) byParent.set(parent,[]);
    byParent.get(parent).push(item);
  }
  const parents=items.filter(item=>item.obligation?.obligation_type==='instalment').sort((a,b)=>String(a.obligation.due_at).localeCompare(String(b.obligation.due_at)));
  const rows=parents.flatMap(parent=>[parent,...(byParent.get(parent.obligation.id)||[]).map(item=>({...item,is_nested_fee:true,parent_description:parent.obligation.description}))]);
  const included=new Set(rows.map(item=>item.obligation?.id));
  return [...rows,...items.filter(item=>item.obligation?.obligation_type!=='late_fee'&&!included.has(item.obligation?.id)).sort((a,b)=>String(a.obligation?.due_at).localeCompare(String(b.obligation?.due_at)))];
}
async function studentData(id){
  const {data:ledgerRows,error:ledgerError}=await supabase.rpc('get_student_money_ledger',{p_student_id:id});
  if(ledgerError) throw ledgerError;
  const ledger=ledgerRows?.[0]?.ledger||[];
  const [o,p,a,proofs]=await Promise.all([
    supabase.from('obligations').select('*').eq('student_id',id).order('due_at'),
    supabase.from('payments').select('*').eq('student_id',id).order('payment_date',{ascending:false}),
    supabase.from('payment_allocations').select('*'),
    supabase.from('payment_proofs').select('*').eq('student_id',id).order('submitted_at',{ascending:false})
  ]);
  for(const x of [o,p,a,proofs]) if(x.error) throw x.error;
  const obligations=o.data||[],ids=new Set(obligations.map(x=>x.id)),alloc=(a.data||[]).filter(x=>ids.has(x.obligation_id));
  const outstanding=obligationBalances(obligations,alloc,ledger);
  if(outstanding.some(x=>x.ledger_missing)) toast('One obligation is missing from the shared financial ledger. Its figures here are worked out from the obligation and its payments, so check it against the Statement.','error');
  const paid=(p.data||[]).filter(x=>['confirmed','reversal'].includes(x.status)).reduce((s,x)=>s+Number(x.amount_minor||0),0);
  const allocated=alloc.reduce((s,x)=>s+Number(x.amount_minor||0),0);
  const refunded=(ledger||[]).filter(e=>e.type==='payment_refund').reduce((sum,e)=>sum+Math.abs(Number(e.amount_minor||0)),0);
  const credit=studentAvailableCreditMinor(paid,allocated,refunded);
  const refundRows=(ledger||[]).filter(e=>e.type==='payment_refund').map(e=>({date:e.date,amount_minor:Math.abs(Number(e.amount_minor||0)),reason:e.description||'Student refund'}));
  const due=outstanding.reduce((s,x)=>s+x.remaining,0);
  return {obligations:outstanding,payments:p.data||[],proofs:proofs.data||[],refundRows,paid,netPaid:paid-refunded,credit,due,allocated,allocations:alloc,owed:outstanding.reduce((s,x)=>s+x.net_obligation_minor,0)};
}
function metric(label,value,sub='',accent=''){return `<div class="metric ${accent}"><span>${label}</span><strong>${value}</strong><small>${sub}</small></div>`;}
function studentMaintenanceScreen(){
 document.body.classList.add('student-maintenance-mode');
 const exitControl=impersonation?'<div class="impersonation-banner"><div><b>Viewing as student</b><small>Administrator session</small></div><button id="exit-student-view">Exit Student View ×</button></div>':'';
 $('.content').innerHTML=exitControl+`<div class="maintenance-screen"><div class="maintenance-orbit" aria-hidden="true"></div><div class="penguin-illustration" role="img" aria-label="Penguin illustration"><svg viewBox="0 0 220 220" width="190" height="190" aria-hidden="true"><ellipse cx="110" cy="198" rx="64" ry="9" fill="#dce3ef"/><path d="M58 91c0-47 23-74 52-74s52 27 52 74v58c0 32-23 55-52 55s-52-23-52-55z" fill="#17243a"/><path d="M79 101c0-31 13-52 31-52s31 21 31 52v48c0 22-13 37-31 37s-31-15-31-37z" fill="#f8fafc"/><ellipse cx="93" cy="91" rx="5" ry="7" fill="#17243a"/><ellipse cx="127" cy="91" rx="5" ry="7" fill="#17243a"/><path d="m110 103-13 10 13 8 13-8z" fill="#e9a33a"/><path d="M59 112c-19 10-27 34-21 53 16-3 30-18 33-38M161 112c19 10 27 34 21 53-16-3-30-18-33-38" fill="#17243a"/><path d="M82 188c-12 4-20 11-19 17 11 4 26 2 37-5M138 188c12 4 20 11 19 17-11 4-26 2-37-5" fill="#e9a33a"/><path d="M73 126c19 12 55 12 74 0v16c-22 12-52 12-74 0z" fill="#4268d8"/><path d="M141 139v28l-13-8" fill="none" stroke="#4268d8" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/></svg></div><span class="eyebrow">CDLS PROM 2027 · STUDENT PORTAL</span><h2>We’ll be right back.</h2><p>The student portal is temporarily under maintenance. Your account and payment records remain safe.</p><p class="muted-text">Please check back in a little while.</p><button class="primary" id="maintenance-refresh">Check again</button></div>`;
 $('#maintenance-refresh').onclick=()=>loadTab();
 if(impersonation)$('#exit-student-view').onclick=stopImpersonation;
}

async function studentOverview(){
 const d=await studentData(student.id);const scheduled=d.owed;
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">STUDENT ACCOUNT</span><h2>Welcome back, ${esc(profile.full_name.split(' ')[0])}.</h2><p>Here’s where your Prom 2027 account stands today.</p></div></div><div class="metrics-grid five-metrics">${metric('Total obligations',money(scheduled),'Instalments plus late fees')}${metric('Net paid',money(d.netPaid),'After reversals and refunds','green')}${metric('Outstanding',money(d.due),'Remaining on obligations')}${metric('Available credit',money(d.credit),'Unallocated payments','blue')}${metric('Package fee',money(student.package_fee_minor),'Total Prom package')}</div><div class="section-grid"><div class="panel"><div class="panel-head"><div><h3>Payment schedule</h3><p>Instalments and additional charges assigned to your account.</p></div><button class="text-button" data-go="payments">View history ${uiIcon('arrow-right')}</button></div>${d.obligations.length?`<div class="table-wrap"><table><thead><tr><th>Obligation</th><th>Due date</th><th>Amount</th><th>Status</th><th></th></tr></thead><tbody>${orderedObligations(d.obligations).map(o=>`<tr class="${o.is_nested_fee?'nested-fee-row':''}"><td><b>${o.is_nested_fee?uiIcon('corner-down-right'):''}${esc(o.description)}</b><small>${esc(o.obligation_type.replace('_',' '))}${o.is_nested_fee?' · '+esc(o.parent_description):''}</small></td><td>${date(o.due_at)}</td><td>${money(o.amount_minor-o.waived)}</td><td><span class="tag ${o.remaining===0?'success':'pending'}">${o.remaining===0?'Paid':money(o.remaining)+' due'}</span></td><td>${payObligationButton(o,o.remaining)}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No instalments have been scheduled yet.</div>'}</div><div class="panel side-panel"><div class="panel-head"><div><h3>Account summary</h3><p>Your current financial position.</p></div></div><div class="summary-line"><span>Total obligations</span><b>${money(scheduled)}</b></div><div class="summary-line"><span>Outstanding balance</span><b>${money(d.due)}</b></div><div class="summary-line"><span>Available credit</span><b>${money(d.credit)}</b></div><div class="summary-note">Each instalment and late fee is listed once. Payments settle obligations through their allocation rows; any remainder is available credit.</div></div></div><div class="panel recent-panel"><div class="panel-head"><div><h3>Recent payments</h3><p>Confirmed transactions only.</p></div></div>${paymentTable(d.payments.slice(0,5),d.proofs)}</div>`;
  bindPaymentProofButtons();
  bindPayObligationButtons();
  $('[data-go="payments"]')?.addEventListener('click',()=>navigateRoute('payments',{obligation:null}));
}
function proofCell(payment,proofs=[]){
 const proof=proofs.find(x=>x.resulting_payment_id===payment.id);
 if(!proof)return '<span class="muted-text">No proof</span>';
 paymentProofById.set(proof.id,proof);
 return `<span class="proof-actions"><button class="text-button" type="button" data-open-proof="${proof.id}">View</button><button class="text-button" type="button" data-download-proof="${proof.id}">Download</button></span>`;
}
function paymentProofFilename(proof){
 const student=(proof.student_name||proof.student_number||'student').trim();
 const context=(proof.context_label||'payment-proof').trim();
 const day=(proof.submitted_at||proof.payment_date||new Date().toISOString()).slice(0,10);
 const leaf=(proof.storage_path||'').split('/').pop(),dot=leaf.lastIndexOf('.');
 const rawExt=dot>0?leaf.slice(dot+1).toLowerCase():'';
 const ext=/^[a-z0-9]{2,5}$/.test(rawExt)?rawExt:'file';
 const clean=value=>value.normalize('NFKD').replace(/[\u0300-\u036f]/g,'').replace(/[^a-zA-Z0-9]+/g,'-').replace(/^-|-$/g,'').slice(0,60)||'proof';
 return `${clean(student)}-${clean(context)}-${day}.${ext}`;
}
async function fetchPaymentProofBlob(proof){
 const {data,error}=await supabase.storage.from(proof.storage_bucket||'payment-proofs').createSignedUrl(proof.storage_path,300);
 if(error||!data?.signedUrl)throw new Error(error?.message||'Could not create a secure proof link.');
 const response=await fetch(data.signedUrl);
 if(!response.ok)throw new Error(`The uploaded file could not be loaded (HTTP ${response.status}).`);
 return await response.blob();
}
function closePaymentProofViewer(){
 const root=$('#payment-proof-viewer-root');if(!root)return;
 if(root._onKey)document.removeEventListener('keydown',root._onKey);
 if(root._objectUrl)URL.revokeObjectURL(root._objectUrl);
 if(root._previousOverflow!==undefined)document.body.style.overflow=root._previousOverflow;
 const dialog=root.querySelector('.proof-viewer-dialog');if(dialog)dialog.style.width='';
 root.innerHTML='';root.remove();
}
async function openPaymentProof(id,download=false){
 const proof=paymentProofById.get(id);if(!proof){toast('The proof record is not available.','error');return;}
 const filename=paymentProofFilename(proof);
 if(download){
  const button=[...document.querySelectorAll('[data-download-proof]')].find(el=>el.dataset.downloadProof===id);
  if(button){button.disabled=true;button.textContent='Downloading…';}
  try{
   const blob=await fetchPaymentProofBlob(proof),url=URL.createObjectURL(blob),anchor=document.createElement('a');
   anchor.href=url;anchor.download=filename;document.body.appendChild(anchor);anchor.click();anchor.remove();
   setTimeout(()=>URL.revokeObjectURL(url),1000);
  }catch(error){
   // A missing file is not a network hiccup: saying "try again" would be a lie.
   const gone=/HTTP 4\d\d/.test(String(error&&error.message||''));
   toast(gone?'The proof file is unavailable. The record has not been changed.':'The proof could not be downloaded. Please try again.','error');
  }
  finally{if(button){button.disabled=false;button.textContent='Download';}}
  return;
 }
 closePaymentProofViewer();
 const root=document.createElement('div');root.id='payment-proof-viewer-root';
 root.className='payment-proof-viewer-root';root.dataset.proofId=id;
 root._previousOverflow=document.body.style.overflow;document.body.style.overflow='hidden';
 root.innerHTML=`<div class="proof-viewer-backdrop" data-proof-viewer-backdrop><section class="proof-viewer-dialog" role="dialog" aria-modal="true" aria-label="Payment proof"><header class="proof-viewer-header"><div><span class="eyebrow">PAYMENT PROOF</span><h3>${esc(filename)}</h3></div><div class="proof-viewer-actions"><button class="small-button" type="button" data-proof-viewer-download>Download</button><button class="close-detail" type="button" data-proof-viewer-close aria-label="Close">${uiIcon('close')}</button></div></header><div class="proof-viewer-body" data-proof-viewer-body><div class="proof-viewer-loading">Loading uploaded proof…</div></div></section></div>`;
 document.body.appendChild(root);
 const close=()=>closePaymentProofViewer();
 const onKey=e=>{if(e.key==='Escape'&&$('#payment-proof-viewer-root')===root)close();};
 root._onKey=onKey;document.addEventListener('keydown',onKey);
 root.querySelector('[data-proof-viewer-close]').onclick=close;
 root.querySelector('[data-proof-viewer-backdrop]').onclick=e=>{if(e.target===e.currentTarget)close();};
 root.querySelector('[data-proof-viewer-download]').onclick=()=>openPaymentProof(id,true);
 try{
  const blob=await fetchPaymentProofBlob(proof);
  if($('#payment-proof-viewer-root')!==root)return;
  const objectUrl=URL.createObjectURL(blob);root._objectUrl=objectUrl;
  const leaf=(proof.storage_path||'').split('/').pop(),dot=leaf.lastIndexOf('.');
  const ext=dot>0?leaf.slice(dot+1).toLowerCase():'';
  const inferredType=/^(png|jpe?g|gif|webp|bmp|avif)$/i.test(ext)?'image/'+(ext==='jpg'?'jpeg':ext):ext==='pdf'?'application/pdf':'';
  const type=blob.type&&blob.type!=='application/octet-stream'?blob.type:inferredType;
  const body=root.querySelector('[data-proof-viewer-body]');
  if(type.startsWith('image/')){
   const img=document.createElement('img');img.className='proof-viewer-image';img.alt='Uploaded payment proof';img.src=objectUrl;
   img.onerror=()=>{body.innerHTML='<div class="notice warning">The uploaded image could not be displayed. The proof row is still available; try downloading the file.</div>';};
    img.onload=()=>{if(img.naturalHeight>img.naturalWidth){const dialog=root.querySelector('.proof-viewer-dialog'),body=root.querySelector('[data-proof-viewer-body]');if(dialog&&body){dialog.classList.add('proof-viewer-portrait');const imageWidth=img.getBoundingClientRect().width;dialog.style.width=`${Math.ceil(imageWidth+body.clientLeft*2+28+2)}px`;}}};
   body.replaceChildren(img);
  }else if(type==='application/pdf'||ext==='pdf'){
   const frame=document.createElement('iframe');frame.className='proof-viewer-pdf';frame.title='Uploaded payment proof PDF';frame.src=objectUrl;
   body.replaceChildren(frame);
  }else{
   body.innerHTML='<div class="proof-viewer-unavailable"><h4>Preview is not available for this file type.</h4><p>You can still download the uploaded proof.</p><button class="primary" type="button" data-proof-viewer-download-body>Download file</button></div>';
   body.querySelector('[data-proof-viewer-download-body]').onclick=()=>openPaymentProof(id,true);
  }
 }catch(error){
  if($('#payment-proof-viewer-root')!==root)return;
  root.querySelector('[data-proof-viewer-body]').innerHTML=`<div class="notice warning proof-viewer-error"><b>Could not load this proof.</b><p>The uploaded file is unavailable right now.</p><p>The proof record has not been changed. Close this window to return to the same filtered list.</p></div>`;
 }
}
function bindPaymentProofButtons(root=$('.content')){
 root?.querySelectorAll('[data-open-proof]').forEach(b=>b.onclick=()=>openPaymentProof(b.dataset.openProof,false));
 root?.querySelectorAll('[data-download-proof]').forEach(b=>b.onclick=()=>openPaymentProof(b.dataset.downloadProof,true));
}
const reviewerNames=new Map();
async function loadReviewerNames(ids){const need=[...new Set((ids||[]).filter(Boolean))].filter(x=>!reviewerNames.has(x));if(!need.length)return;const {data,error}=await supabase.from('profiles').select('id,full_name').in('id',need);if(error)return;(data||[]).forEach(p=>reviewerNames.set(p.id,p.full_name||'Committee member'));}
function reviewerLabel(p){if(!p||!p.reviewed_by)return '';const n=reviewerNames.get(p.reviewed_by)||'Committee member';const w=p.reviewed_at?new Date(p.reviewed_at).toLocaleString('en-GB',{day:'2-digit',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit'}):'';return (p.status==='approved'?'Approved':'Rejected')+' by '+n+(w?', '+w:'');}

function paymentTable(rows,proofs=[]){return rows.length?`<div class="table-wrap"><table><thead><tr><th>Date</th><th>Reference</th><th>Method</th><th>Amount</th><th>Status</th><th>Proof</th></tr></thead><tbody>${rows.map(p=>`<tr><td>${date(p.payment_date)}</td><td>${esc(p.payment_reference||'—')}</td><td>${titleCase(p.payment_method)}</td><td>${money(p.amount_minor)}</td><td><span class="tag ${p.status==='confirmed'?'success':'muted'}">${titleCase(p.status)}</span></td><td>${proofCell(p,proofs)}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No payment transactions yet.</div>';}

let paymentSettingsCache=null;
async function loadPaymentSettings(){
 if(paymentSettingsCache)return paymentSettingsCache;
 const {data}=await supabase.from('settings').select('setting_key,setting_value').in('setting_key',['instapay_payment_url','instapay_qr_path']);
 const map={};(data||[]).forEach(r=>{map[r.setting_key]=r.setting_value;});
 const link=typeof map.instapay_payment_url==='string'?map.instapay_payment_url.trim():'';
 const qrPath=typeof map.instapay_qr_path==='string'?map.instapay_qr_path.trim():'';
 let qrUrl='';
 if(qrPath){const slash=qrPath.indexOf('/');const bucket=slash>0?qrPath.slice(0,slash):'payment-assets';const obj=slash>0?qrPath.slice(slash+1):qrPath;
  const {data:signed}=await supabase.storage.from(bucket).createSignedUrl(obj,3600);qrUrl=signed?.signedUrl||'';}
 paymentSettingsCache={link,qrPath,qrUrl};
 return paymentSettingsCache;
}
function paymentSelection(obligations,selectedId=null,remainingKey='remaining'){
 const rows=(obligations||[]).map(o=>({...o,remaining:Number(o[remainingKey]??o.remaining??o.remaining_minor??0)}));
 const unpaid=rows.filter(o=>o.obligation_type!=='late_fee'&&o.remaining>0).sort((a,b)=>String(a.due_at).localeCompare(String(b.due_at)));
 const intent=rows.find(o=>o.id===selectedId&&o.remaining>0)||unpaid[0]||null;
 const feeRows=intent?rows.filter(o=>o.obligation_type==='late_fee'&&o.parent_obligation_id===intent.id&&o.remaining>0):[];
 const feeTotal=feeRows.reduce((sum,o)=>sum+o.remaining,0);
 return {intent,feeRows,feeTotal,payTotal:intent?intent.remaining+feeTotal:0};
}
function payObligationButton(o,remaining){return Number(remaining)>0?'<button class="small-button" data-pay-obligation="'+esc(o.id)+'">Pay</button>':'';}
function bindPayObligationButtons(root=$('.content')){root?.querySelectorAll('[data-pay-obligation]').forEach(b=>b.onclick=()=>navigateRoute('payments',{obligation:b.dataset.payObligation}));}
function focusProofAmount(){const input=$('#proof-amount');if(!input||!paymentIntent)return;input.focus();input.scrollIntoView({behavior:'smooth',block:'center'});}
function payPanelHtml(intent,pay,feeRows=[],feeTotal=0,payTotal=0){
 const amount=payTotal>0?money(payTotal):'';
 const noSchedule=!intent?'<p class="muted-text">You have no scheduled instalment. You can still pay any amount you owe.</p>':'';
 const heading=intent?'<h3>'+esc(intent.description)+'</h3><p>Due '+date(intent.due_at)+' · Outstanding '+money(payTotal)+'</p>':'<h3>Make a payment</h3>';
 const breakdown=feeTotal>0?'<p class="muted-text" style="margin:2px 0 0">Instalment '+money(intent.remaining)+' plus late fee '+money(feeTotal)+' = <b>'+amount+'</b></p>':'';
 const link=pay.link?`<a class="primary pay-link" href="${esc(pay.link)}" target="_blank" rel="noopener" style="display:inline-block;text-decoration:none;margin:10px 0 4px">Pay with InstaPay</a>`:`<p class="muted-text">The InstaPay payment link is not set. Ask the committee for the payment link.</p>`;
 const qr=pay.qrUrl?`<figure style="margin:14px 0 0;text-align:left"><img src="${esc(pay.qrUrl)}" alt="InstaPay payment QR code" width="220" height="236" style="width:220px;max-width:100%;height:auto;border-radius:8px;background:#fff;padding:8px;display:block"><figcaption class="muted-text" style="margin-top:6px">${amount?`Or scan this InstaPay code to pay ${amount}.`:"Scan this InstaPay code to pay."}</figcaption></figure>`:`<p class="muted-text">The InstaPay QR code is not set. Ask the committee for the QR code.</p>`;
 return `<div class="payment-intent panel"><div><span class="eyebrow">PAYMENT</span>${heading}${noSchedule}${amount?`<p class="pay-amount" style="font-size:1.05rem;margin:8px 0 0">Suggested amount: <b>${amount}</b></p>`:""}${breakdown}${link}${qr}</div></div>`;
}

async function studentPayments(){const d=await studentData(student.id);
 const {intent,feeRows,feeTotal,payTotal}=paymentSelection(d.obligations,paymentIntent);
 const paySettings=await loadPaymentSettings();$('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">ACCOUNT ACTIVITY</span><h2>Payments & obligations</h2><p>A complete view of payments, scheduled instalments and submitted proofs.</p></div></div>${payPanelHtml(intent,paySettings,feeRows,feeTotal,payTotal)}<div class="metrics-grid compact">${metric('Total obligations',money(d.owed),'Instalments plus late fees')}${metric('Total paid',money(d.netPaid),'Net of reversals and refunds','green')}${metric('Outstanding',money(d.due),'Unsettled obligations')}${metric('Available credit',money(d.credit),'Payments not allocated','blue')}</div><div class="panel"><div class="panel-head"><div><h3>Your charges</h3><p>Each instalment and late fee is settled by its allocation rows.</p></div></div>${d.obligations.length?`<div class="table-wrap"><table><thead><tr><th>Obligation</th><th>Due date</th><th>Original</th><th>Allocated</th><th>Outstanding</th></tr></thead><tbody>${orderedObligations(d.obligations).map(o=>`<tr class="${o.is_nested_fee?'nested-fee-row':''}"><td><b>${o.is_nested_fee?uiIcon('corner-down-right'):''}${esc(o.description)}</b><small>${esc(o.obligation_type.replace('_',' '))}${o.is_nested_fee?' · '+esc(o.parent_description):''}</small></td><td>${date(o.due_at)}</td><td>${money(o.amount_minor-o.waived)}</td><td>${money(o.paid)}</td><td>${money(o.remaining)}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No obligations scheduled.</div>'}</div><div class="panel"><div class="panel-head"><div><h3>Payment history</h3><p>Transactions recorded against your account.</p></div></div>${paymentTable(d.payments,d.proofs)}</div><div class="panel"><div class="panel-head"><div><h3>Refunds</h3><p>Refunds returned to your account.</p></div></div>${d.refundRows.length?`<div class="table-wrap"><table><thead><tr><th>Date</th><th>Amount</th><th>Reason</th></tr></thead><tbody>${d.refundRows.map(r=>`<tr><td>${statementDate(r.date)}</td><td>${'-'+money(r.amount_minor)}</td><td>${esc(r.reason)}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No refunds recorded.</div>'}</div><div class="panel"><div class="panel-head"><div><h3>Submitted payment proofs</h3><p>Proofs do not count as payments until approved.</p></div></div>${d.proofs.length?`<div class="table-wrap"><table><thead><tr><th>Submitted</th><th>Claimed amount</th><th>Status</th><th>Review note</th></tr></thead><tbody>${d.proofs.map(p=>`<tr><td>${new Date(p.submitted_at).toLocaleDateString()}</td><td>${money(p.claimed_amount_minor)}${proofAmountDifference(p)}</td><td><span class="tag ${p.status==='approved'?'success':p.status==='rejected'?'danger':'pending'}">${titleCase(p.status)}</span></td><td>${esc(p.reviewer_note||'—')}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No payment proofs submitted.</div>'}</div>${proofUploadPanel(payTotal)}`;
 bindPaymentProofButtons();bindPayObligationButtons();if(paymentIntent)focusProofAmount();attachProofUpload(false);}
/* ---------- student experience: one page, one job ---------- */
let studentProofBusy=false;
const egp=(minor=0)=>{const n=Number(minor||0)/100;return new Intl.NumberFormat('en-GB',{maximumFractionDigits:2}).format(n)+' EGP';};
const studentTypeLabel=(t)=>t==='instalment'?'Deposit':t==='late_fee'?'Late fee':t==='adjustment'?'Extra charge':titleCase(String(t||'Charge'));
const longDate=(v)=>{if(!v)return '';return new Date(v+'T00:00:00').toLocaleDateString('en-GB',{day:'numeric',month:'long',year:'numeric'});};
const dayMonth=(v)=>{if(!v)return '';return new Date(v+'T00:00:00').toLocaleDateString('en-GB',{day:'numeric',month:'long'});};
const proofStatusText=(s)=>s==='approved'?'Approved by the committee':s==='rejected'?'Not accepted - ask the committee why':'Received, waiting for the committee';
function paymentTime(row){const value=row&&(row.created_at||row.payment_date);const parsed=value?Date.parse(value):NaN;return Number.isNaN(parsed)?0:parsed;}
function orderPaymentHistory(payments){
 const all=(payments||[]).filter(row=>['confirmed','reversal'].includes(row.status));
 const reversalsOf=new Map();
 all.filter(row=>row.reverses_payment_id).forEach(row=>{
  const key=row.reverses_payment_id;
  if(!reversalsOf.has(key))reversalsOf.set(key,[]);
  reversalsOf.get(key).push(row);
 });
 const parents=all.filter(row=>!row.reverses_payment_id).sort((a,b)=>paymentTime(b)-paymentTime(a));
 const ordered=[];
 parents.forEach(parent=>{
  ordered.push({row:parent,reversal:false,parent:null});
  (reversalsOf.get(parent.id)||[]).sort((a,b)=>paymentTime(a)-paymentTime(b)).forEach(reversal=>ordered.push({row:reversal,reversal:true,parent}));
  reversalsOf.delete(parent.id);
 });
 const orphans=[];reversalsOf.forEach(list=>list.forEach(row=>orphans.push({row,reversal:true,parent:null})));
 orphans.sort((a,b)=>paymentTime(b.row)-paymentTime(a.row));
 return ordered.concat(orphans);
}
function paymentWhen(entry,showTime){
 const row=entry.row;const day=longDate(row.payment_date||String(row.created_at||'').slice(0,10));
 if(!showTime)return day;
 const stamp=row.created_at?new Date(row.created_at):null;
 return stamp&&!Number.isNaN(stamp.getTime())?day+' at '+stamp.toLocaleTimeString('en-GB',{hour:'2-digit',minute:'2-digit'}):day;
}
function studentCoverage(d,payment){
 const rows=(d.allocations||[]).filter(a=>a.payment_id===payment.id&&!a.reverses_allocation_id);
 if(Number(payment.amount_minor)<0)return 'Money taken back off your account';
 if(!rows.length)return 'Kept for your next deposit';
 return rows.map(a=>{const ob=(d.obligations||[]).find(o=>o.id===a.obligation_id);return ob?studentTypeLabel(ob.obligation_type)+' due '+dayMonth(ob.due_at):'A deposit';}).join(', ');
}
function attachStudentProofUpload(studentId,asAdmin=false){
 const form=$('#student-proof-form');if(!form)return;
 const fail=(message)=>{const err=$('#student-proof-error');if(err){err.textContent=message;err.hidden=false;}};
 form.onsubmit=async e=>{
  e.preventDefault();
  if(studentProofBusy)return;
  const btn=$('#student-proof-submit');
  const fileInput=$('#student-proof-file');
  const file=fileInput?.files?.[0];
  const amount=Number($('#student-proof-amount')?.value);
  const err=$('#student-proof-error');if(err)err.hidden=true;
  if(!file){fail('Choose the receipt photo or PDF first.');return;}
  if(!amount||amount<=0){fail('Type the amount you paid, in EGP.');return;}
  if(file.size>10*1024*1024){fail('That file is bigger than 10 MB. Send a smaller photo or PDF.');return;}
  studentProofBusy=true;
  btn.disabled=true;btn.textContent='Sending…';
  const safeName=file.name.replace(/[^a-zA-Z0-9._-]/g,'_');
  const path=`${studentId}/${Date.now()}_${safeName}`;
  const {error:uploadError}=await supabase.storage.from('payment-proofs').upload(path,file,{upsert:false,contentType:file.type||'application/octet-stream'});
  if(uploadError){studentProofBusy=false;btn.disabled=false;btn.textContent='Try again';fail('That did not upload. Your file is still chosen, so you can send it again.');return;}
  const {error}=await supabase.rpc(asAdmin?'admin_submit_payment_proof':'submit_payment_proof',{p_claimed_amount_minor:Math.round(amount*100),p_storage_path:path,p_student_note:$('#student-proof-note')?.value||null});
  if(error){await supabase.storage.from('payment-proofs').remove([path]);studentProofBusy=false;btn.disabled=false;btn.textContent='Try again';fail('That did not send. Your file is still chosen, so you can try again.');return;}
  studentProofBusy=false;
  form.innerHTML=`<div class="student-proof-done"><b>Receipt received.</b><span>Waiting for the committee to check it. You do not need to send it again.</span></div>`;
 };
}
function studentHomeHtml(d,pay,opts={}){
 const obls=orderedObligations(d.obligations);
 const dueMinor=Number(d.due||0);
 const unpaid=obls.filter(o=>Number(o.remaining)>0).sort((a,b)=>String(a.due_at).localeCompare(String(b.due_at)));
 const unpaidCharges=unpaid.filter(o=>o.obligation_type!=='late_fee');
 const next=unpaidCharges[0]||null;
 const fees=next?unpaid.filter(o=>o.obligation_type==='late_fee'&&o.parent_obligation_id===next.id):[];
 const payTotal=dueMinor;
 const dated=obls.filter(o=>o.due_at).sort((a,b)=>String(a.due_at).localeCompare(String(b.due_at)));
 const upcoming=dated.filter(o=>String(o.due_at)>=localDateInputValue())[0]||null;
 const credit=Number(d.credit||0);
 const firstName=String(opts.firstName||profile.full_name||'').split(' ')[0]||'there';
 const head=dueMinor>0
  ?`<p class="eyebrow">WHAT YOU OWE</p><h1 class="student-amount">You owe ${egp(dueMinor)}</h1>${next?`<p class="student-due">Due ${longDate(next.due_at)}</p>`:''}`
  :`<p class="eyebrow">YOUR BALANCE</p><h1 class="student-amount paid-up">You’re paid up</h1><p class="student-due">${upcoming?`Next deposit: ${longDate(upcoming.due_at)}`:'Nothing else is scheduled right now'}</p>`;
 const feeList=[...new Set([...fees,...(next&&next.obligation_type==='late_fee'?[next]:[])])];
 const breakdownRows=[
  ...unpaidCharges.map(o=>`<li>${egp(o.remaining)} ${studentTypeLabel(o.obligation_type).toLowerCase()}${o.description?' - '+esc(o.description):''}</li>`),
  ...unpaid.filter(o=>o.obligation_type==='late_fee').map(f=>{const parent=obls.find(o=>o.id===f.parent_obligation_id)||{};return `<li>${egp(f.remaining)} late fee, after the ${dayMonth(parent.due_at)} deadline</li>`;})
 ].filter(Boolean).join('');
 const breakdown=breakdownRows?`<ul class="student-breakdown">${breakdownRows}</ul>`:'';
 const creditLine=credit<=0?'':`<p class="student-credit"><b>${egp(credit)} credit.</b> ${payTotal>0?(credit>=payTotal?`That covers your next deposit of ${egp(payTotal)} in full.`:`It comes off what you owe next.`):'It will come off your next deposit.'}</p>`;
 const payButton=pay.link
  ?`<a class="primary student-pay-button" href="${esc(pay.link)}" target="_blank" rel="noopener">${payTotal>0?`Pay ${egp(payTotal)} with InstaPay`:'Pay with InstaPay'} ${uiIcon('arrow-right')}</a>`
  :`<p class="student-help">The committee has not set the InstaPay link yet. Ask them for it and send the receipt below.</p>`;
 const payBlock=`${payButton}<p class="student-help">${payTotal>0?'Pay, then send the receipt below so the committee can mark it off.':'You can pay any amount at any time, then send the receipt below.'}</p>`;
 const qr=pay.qrUrl?`<details class="student-qr"><summary>Or scan the InstaPay code</summary><figure><img src="${esc(pay.qrUrl)}" alt="InstaPay payment QR code" width="220" height="236" onerror="this.closest('details').remove()"><figcaption>${payTotal>0?`Scan this to pay ${egp(payTotal)}.`:'Scan this to pay any amount.'}</figcaption></figure></details>`:'';
 const pendingProofs=(d.proofs||[]).filter(p=>p.status==='pending');
 const proofBlock=`
  <div class="student-proof-wrap">
   <h2 class="student-proof-title">Already paid?</h2>
   <p class="student-help">Send the receipt and the committee will mark it off.</p>
   ${pendingProofs.length?`<p class="student-proof-status">${proofStatusText('pending')}</p>`:''}
   <form id="student-proof-form" class="student-proof" novalidate>
    <input id="student-proof-file" type="file" accept="image/*,application/pdf" aria-label="Receipt photo or PDF">
    <div class="student-proof-row">
     <input id="student-proof-amount" type="number" min="0.01" step="0.01" inputmode="decimal" placeholder="Amount paid (EGP)" value="${payTotal>0?(payTotal/100).toFixed(2):''}" aria-label="Amount you paid in EGP">
     <button class="primary" type="submit" id="student-proof-submit">Send receipt</button>
    </div>
    <input id="student-proof-note" placeholder="Anything the committee should know (optional)" aria-label="Note for the committee">
    <p class="student-proof-error" id="student-proof-error" hidden></p>
    <p class="student-help small">Photo or PDF, up to 10 MB.</p>
   </form>
  </div>`;
 const feesUnder=(o)=>unpaid.filter(f=>f.obligation_type==='late_fee'&&f.parent_obligation_id===o.id);
 const upcomingUnpaid=obls.filter(o=>o.obligation_type!=='late_fee'&&(Number(o.remaining)>0||feesUnder(o).some(f=>Number(f.remaining)>0))).sort((a,b)=>String(a.due_at).localeCompare(String(b.due_at)));
 const roundProgress=(o)=>{
  const fees=feesUnder(o);
  const total=Number(o.amount_minor||0)-Number(o.waived||0)+fees.reduce((sum,f)=>sum+Number(f.amount_minor||0)-Number(f.waived||0),0);
  const left=Number(o.remaining||0)+fees.reduce((sum,f)=>sum+Number(f.remaining||0),0);
  const paid=Math.max(0,Math.min(total,total-left));
  const percent=total>0?Math.round((paid/total)*100):0;
  return {total,paid,percent};
 };
 const upcomingLabel=(o)=>{const parent=o.obligation_type==='late_fee'?obls.find(x=>x.id===o.parent_obligation_id):null;
  return o.obligation_type==='late_fee'?'Late fee, after the '+(parent&&parent.due_at?dayMonth(parent.due_at):'deadline')+' deadline':studentTypeLabel(o.obligation_type)+(o.description?' - '+o.description:'');};
 const upcomingList=upcomingUnpaid.length
  ?`<ul class="student-history-list">${upcomingUnpaid.map((o,i)=>{const progress=roundProgress(o);return `<li${i===0?' class="is-next"':''}><div><b>${egp(progress.total-progress.paid)}</b><span>Due ${longDate(o.due_at)}</span><span class="student-covered">${esc(upcomingLabel(o))}</span><span class="student-progress"><i style="width:${progress.percent}%"></i></span><span class="student-progress-note">${egp(progress.paid)} of ${egp(progress.total)} paid</span></div>${i===0?'<span class="tag pending">Next</span>':''}</li>${feesUnder(o).map(f=>`<li class="student-fee-row"><div><b>${egp(f.remaining)}</b><span>Late fee, after the ${dayMonth(o.due_at)} deadline</span></div></li>`).join('')}`;}).join('')}</ul>`
  :(upcoming?`<p class="student-help">Your next deposit, due ${longDate(upcoming.due_at)}, is already covered by what you have paid.</p>`:`<p class="student-help">Nothing else is scheduled.</p>`);
 const proofBacked=new Set((d.proofs||[]).map(row=>row.resulting_payment_id).filter(Boolean));
 const proofByPayment=new Map((d.proofs||[]).filter(row=>row.resulting_payment_id).map(row=>[row.resulting_payment_id,row]));
 const adjustmentNote=(proof)=>proof&&proof.approved_amount_minor!==null&&proof.approved_amount_minor!==undefined&&Number(proof.approved_amount_minor)!==Number(proof.claimed_amount_minor)
  ?`You sent ${egp(proof.claimed_amount_minor)}. The committee approved ${egp(proof.approved_amount_minor)}.`
  :'';
 const paidRows=orderPaymentHistory(d.payments);
 const dateCounts={};paidRows.forEach(entry=>{const key=entry.row.payment_date||String(entry.row.created_at||'').slice(0,10);dateCounts[key]=(dateCounts[key]||0)+1;});
 const history=paidRows.length
  ?`<ul class="student-history-list">${paidRows.map(entry=>{const row=entry.row;const showTime=(dateCounts[row.payment_date||String(row.created_at||'').slice(0,10)]||0)>1;return `<li class="${entry.reversal?'is-reversal':''}"><div><b>${entry.reversal?'Money taken back: '+egp(Math.abs(Number(row.amount_minor||0))):egp(row.amount_minor)}</b><span>${paymentWhen(entry,showTime)}${row.payment_reference?' · '+esc(row.payment_reference):''}</span>${entry.reversal?'<span class="student-source">Reversed by the committee</span>':(proofBacked.has(row.id)?(adjustmentNote(proofByPayment.get(row.id))?`<span class="student-source">${esc(adjustmentNote(proofByPayment.get(row.id)))}</span>`:''):'<span class="student-source">Recorded by the committee</span>')}</div></li>`;}).join('')}</ul>`
  :`<p class="student-help">Nothing recorded yet.</p>`;
 const proofHistory=(d.proofs||[]).length
  ?`<ul class="student-history-list">${(d.proofs||[]).map(p=>`<li><div><b>${egp(p.approved_amount_minor!=null&&Number(p.approved_amount_minor)>0?p.approved_amount_minor:p.claimed_amount_minor)} receipt</b><span>${longDate(String(p.submitted_at||'').slice(0,10))}</span><span class="student-covered">${esc(proofStatusText(p.status))}${adjustmentNote(p)?' - '+esc(adjustmentNote(p)):''}</span></div></li>`).join('')}</ul>`
  :'';
 const html=`
  <div class="student-page">
   <p class="student-greet">Hi ${esc(firstName)}.</p>
   <section class="student-hero">
    ${head}
    ${breakdown}
    <div class="student-pay">${payBlock}${qr}</div>
    ${proofBlock}
   </section>
   <section class="student-summary">
    <div class="student-summary-grid">
     <div class="student-summary-card"><span>Paid so far</span><b>${egp(d.netPaid)}</b></div>
     <div class="student-summary-card"><span>Total to pay</span><b>${egp(Number(d.owed||0))}</b></div>
     <div class="student-summary-card"><span>Still owed</span><b>${egp(dueMinor)}</b></div>
     <div class="student-summary-card"><span>Credit</span><b>${egp(credit)}</b></div>
    </div>
    ${creditLine}
   </section>
   <section class="student-history">
    <h2>What’s coming</h2>
    ${upcomingList}
   </section>
   <section class="student-history">
    <h2>What you’ve paid</h2>
    <p class="student-help">Received in total: ${egp(d.netPaid)}.</p>
    ${history}
   </section>
   ${proofHistory?`<section class="student-history"><h2>Receipts you’ve sent</h2>${proofHistory}</section>`:''}
  </div>`;
 return html;
}
async function studentHome(){
 const d=await studentData(student.id);
 const pay=await loadPaymentSettings();
 $('.content').innerHTML=studentHomeHtml(d,pay,{studentId:student.id});
 attachStudentProofUpload(student.id,false);
}

async function todayPage(){
 const canProofs=profile.role==='super_admin'||permissionCache.view_proofs===true;
 const canStudents=profile.role==='super_admin'||permissionCache.view_students===true;
 const canLedger=profile.role==='super_admin'||permissionCache.view_financial_records===true;
 const canRecordMoney=canAccessSubview('money','finance');
 const [proofRows,resetRows,directory,paymentsRows,roundsRows,studentsRows]=await Promise.all([
  canProofs?supabase.from('payment_proofs').select('id,status'):Promise.resolve({data:[],error:null}),
  canStudents?supabase.from('student_password_reset_requests').select('id').eq('status','pending'):Promise.resolve({data:[],error:null}),
  canStudents?supabase.from('student_financial_directory').select('student_id,full_name,outstanding_minor'):Promise.resolve({data:[],error:null}),
  canLedger?supabase.from('payments').select('amount_minor,status'):Promise.resolve({data:[],error:null}),
  supabase.from('deposit_rounds').select('id'),
  canStudents?supabase.from('students').select('id,is_active'):Promise.resolve({data:[],error:null})
 ]);
 for(const result of [proofRows,resetRows,directory,paymentsRows,roundsRows,studentsRows])if(result.error)throw result.error;
 const pendingProofs=(proofRows.data||[]).filter(row=>row.status==='pending').length;
 const pendingResets=(resetRows.data||[]).length;
 const owing=(directory.data||[]).filter(row=>Number(row.outstanding_minor)>0);
 const netPayments=(paymentsRows.data||[]).reduce((sum,row)=>sum+Number(row.amount_minor||0),0);
 const depositRounds=(roundsRows.data||[]).length;
 const activeStudents=(studentsRows.data||[]).filter(row=>row.is_active).length;
 const greeting=new Date().getHours()<12?'morning':new Date().getHours()<18?'afternoon':'evening';
 const firstName=String(profile.full_name||'').split(' ')[0]||'there';
 const queue=[
  canProofs?`<button class="queue-row" type="button" data-go-view="proofs"><span><b>${pendingProofs}</b> payment ${pendingProofs===1?'proof':'proofs'} awaiting review</span><span class="tag ${pendingProofs?'pending':'muted'}">${pendingProofs?'Review':'Clear'}</span></button>`:'',
  canStudents?`<button class="queue-row" type="button" data-go-access="resets"><span><b>${pendingResets}</b> password reset ${pendingResets===1?'request':'requests'} waiting</span><span class="tag ${pendingResets?'pending':'muted'}">${pendingResets?'Open':'Clear'}</span></button>`:'',
  canStudents?`<button class="queue-row" type="button" data-go-tab="students"><span><b>${owing.length}</b> ${owing.length===1?'student':'students'} still owing</span><span class="tag ${owing.length?'pending':'success'}">${owing.length?'Open':'Settled'}</span></button>`:''
 ].filter(Boolean).join('');
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">COMMITTEE WORKSPACE</span><h2>Good ${greeting}, ${esc(firstName)}.</h2><p>What needs a person now, then the way in to everything else.</p></div><span class="student-tag">${profile.role==='super_admin'?'SUPER ADMIN':'COMMITTEE'}</span></div>
 <div class="metrics-grid">${metric('Active students',canStudents?activeStudents:'—','Student accounts')}${metric('Net payments',canLedger?money(netPayments):'—','After reversals','green')}${metric('Pending proofs',canProofs?pendingProofs:'—','Awaiting review','blue')}${metric('Deposit rounds',depositRounds,'Scheduled rounds')}</div>
 <div class="panel"><div class="panel-head"><div><h3>Waiting on you</h3><p>Each row opens the page that clears it.</p></div></div><div class="queue-list">${queue||'<p class="muted-text">Nothing is waiting. The queue is clear.</p>'}</div></div>
 <div class="panel"><div class="panel-head"><div><h3>Quick links</h3><p>The pages behind this one.</p></div></div>
  ${canStudents?`<button class="quick-link" type="button" data-go-tab="students">${uiIcon('students')} <span>Student directory</span>${uiIcon('chevronRight')}</button>`:''}
  ${canRecordMoney?`<button class="quick-link" type="button" data-go-money="finance">${uiIcon('finance')} <span>Record a payment, or manage rounds</span>${uiIcon('chevronRight')}</button>`:''}${canLedger?`<button class="quick-link" type="button" data-go-money="statement">${uiIcon('finance')} <span>Statement</span>${uiIcon('chevronRight')}</button>`:''}
  ${profile.role==='super_admin'?`<button class="quick-link" type="button" data-go-tab="log">${uiIcon('audit')} <span>Activity log</span>${uiIcon('chevronRight')}</button>`:''}
 </div>`;
 $('.content').querySelectorAll('[data-go-tab]').forEach(b=>b.onclick=()=>navigateRoute(b.dataset.goTab));
 $('.content').querySelectorAll('[data-go-view]').forEach(b=>b.onclick=()=>navigateRoute('today',{view:b.dataset.goView}));
 $('.content').querySelectorAll('[data-go-money]').forEach(b=>b.onclick=()=>navigateRoute('money',{view:b.dataset.goMoney}));
 $('.content').querySelectorAll('[data-go-access]').forEach(b=>b.onclick=()=>navigateRoute('access',{view:b.dataset.goAccess}));
}

async function adminOverview(){
 const [s,pf,pay,rounds]=await Promise.all([supabase.from('students').select('id,student_number,package_fee_minor,is_active'),supabase.from('payment_proofs').select('id,status,claimed_amount_minor'),supabase.from('payments').select('amount_minor,status'),supabase.from('deposit_rounds').select('id')]);
 for(const x of [s,pf,pay,rounds])if(x.error)throw x.error;
 const students=s.data||[], proofs=pf.data||[], payments=pay.data||[];const net=payments.reduce((a,p)=>a+Number(p.amount_minor),0);
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">COMMITTEE WORKSPACE</span><h2>Good ${new Date().getHours()<12?'morning':new Date().getHours()<18?'afternoon':'evening'}, ${esc(profile.full_name.split(' ')[0])}.</h2><p>Prom 2027 financial operations at a glance.</p></div><span class="student-tag">${profile.role==='super_admin'?'SUPER ADMIN':'COMMITTEE'}</span></div><div class="metrics-grid">${metric('Active students',permissionCache.view_students?students.filter(s=>s.is_active).length:'—','Student accounts')}${metric('Net payments',permissionCache.view_financial_records?money(net):'—','After reversals','green')}${metric('Pending proofs',permissionCache.view_proofs?proofs.filter(p=>p.status==='pending').length:'—','Awaiting review','blue')}${metric('Deposit rounds',rounds.data?.length||0,'Scheduled rounds')}</div><div class="section-grid"><div class="panel"><div class="panel-head"><div><h3>Review queue</h3><p>Payment proofs awaiting committee action.</p></div>${permissionCache.view_proofs||profile.role==='super_admin'?`<button class="text-button" data-go="proofs">Open queue ${uiIcon('arrow-right')}</button>`:''}</div><div class="queue-number">${permissionCache.view_proofs?proofs.filter(p=>p.status==='pending').length:'—'}<small>pending proofs</small></div><p class="muted-text">Approve or reject submitted proofs. An approval creates one confirmed payment and allocates it automatically.</p></div><div class="panel side-panel"><div class="panel-head"><div><h3>Quick links</h3><p>Common finance actions.</p></div></div>${permissionCache.view_students||profile.role==='super_admin'?`<button class="quick-link" data-go="students">${uiIcon('students')} <span>Student directory</span>${uiIcon('chevronRight')}</button>`:''}${permissionCache.view_proofs||profile.role==='super_admin'?`<button class="quick-link" data-go="proofs">${uiIcon('proofs')} <span>Payment proof review</span>${uiIcon('chevron-right')}</button>`:''}${profile.role==='super_admin'?`<button class="quick-link" data-go="accounts">${uiIcon('accounts')} <span>Account management</span>${uiIcon('chevron-right')}</button><button class="quick-link" data-go="settings">${uiIcon('settings')} <span>Committee permissions</span>${uiIcon('chevron-right')}</button>`:''}</div></div>`;
 $('.content').querySelectorAll('[data-go]').forEach(b=>b.onclick=()=>navigateRoute(b.dataset.go));
 }
async function createStudentLoginDialog(refresh){
 const v=await showPortalDialog({title:'Create a student login',description:'A temporary password is generated once and shown once. The student must change it at first sign-in.',fields:[{name:'name',label:'Full name'},{name:'email',label:'Email address',type:'email'},{name:'number',label:'Student number',required:false,placeholder:'e.g. 2027-031'},{name:'fee',label:'Package fee (EGP)',type:'number',value:'8500',min:'0.01',step:'0.01'}],submitLabel:'Create login'});
 if(!v)return;
 const {data,error}=await supabase.functions.invoke('admin-create-account',{body:{full_name:String(v.name||'').trim(),email:String(v.email||'').trim(),role:'student',student_number:String(v.number||'').trim()||undefined,package_fee_minor:Math.round(Number(v.fee)*100)}});
 if(error||data?.error){
  // The function answers with a plain sentence in its body; read it instead of
  // showing the transport's own wording ("non-2xx status code").
  let detail=data?.error||error?.message||'Account creation failed.';
  try{
   const response=error?.context;
   const body=response&&typeof response.clone==='function'?await response.clone().json():response&&typeof response.json==='function'?await response.json():null;
   detail=body?.error||body?.message||detail;
  }catch{}
  toast(plainMessage(detail),'error');
  return;
 }
 if(!data?.success||!data?.temporary_password){toast('The server may have created this account but did not return its credentials. Check the list before retrying.','error');await refresh();return;}
 // Same credential dialog shape as the committee flow: the temporary password,
 // a copy button, and a button that really sends the welcome mail so the student
 // can set their own password instead of the admin passing one on.
 let host=document.getElementById('credential-modal');
 if(!host){host=document.createElement('div');host.id='credential-modal';document.body.appendChild(host);}
 const who=String(v.name||'').trim();
 // Creating the account sends nothing. The dialog shows the password and the
 // one-time link; the mail leaves only when the button is pressed.
 let welcomeLink=null;
 try{
  const linkResult=await supabase.functions.invoke('admin-account-link',{body:{user_id:data.user_id}});
  welcomeLink=linkResult.data?.reset_url||null;
 }catch{}
 const welcomeNotice=`Nothing has been sent yet. Share the password or the one-time link below, or press Send welcome email and it will go to ${esc(data.email)} once.`;
 host.innerHTML='<div class="modal-backdrop"><div class="modal"><div class="panel-head"><div><span class="eyebrow">ACCOUNT CREATED</span><h3>Temporary login credentials</h3></div></div><div class="notice">Share these with '+esc(who)+' privately. The password is shown once and must be changed at first sign-in.</div><div class="notice">'+welcomeNotice+'</div><label>Email</label><div class="credential-value">'+esc(data.email)+'</div><label>Temporary password</label><div class="credential-value password-value">'+esc(data.temporary_password)+'</div>'+ (welcomeLink?'<label>One-time sign-in link</label><div class="credential-value password-value">'+esc(welcomeLink)+'</div>':'') + '<div id="sw-result"></div><div class="modal-actions"><button class="small-button" type="button" id="sw-send">Send welcome email</button><button class="small-button" type="button" id="sw-copy">Copy credentials</button><button class="primary" type="button" id="sw-done">Done</button></div></div></div>';
 const swResult=$('#sw-result');
 $('#sw-send').onclick=async e=>{
  const b=e.currentTarget;const label=b.textContent;b.disabled=true;b.textContent='Sending…';
  try{
   const res=await supabase.functions.invoke('student-welcome-email',{body:{user_id:data.user_id}});
   const problem=res.error||res.data?.error;
   swResult.innerHTML=problem?`<div class="notice warning">${esc(plainMessage(problem.message||problem))}</div>`:`<div class="notice">Welcome email sent to ${esc(res.data?.sent_to||data.email)}. It is safe to send again; each send issues a fresh link.</div>`;
  }catch(err){swResult.innerHTML=`<div class="notice warning">${esc(err?.message||String(err))}</div>`;}
  b.disabled=false;b.textContent=label;
 };
 $('#sw-copy').onclick=async()=>{try{await navigator.clipboard.writeText('Email: '+data.email+'\nTemporary password: '+data.temporary_password);toast('Credentials copied.');}catch{toast('Clipboard access was unavailable.','error');}};
 $('#sw-done').onclick=async()=>{host.innerHTML='';await refresh();};
 await refresh();
}

// Re-reads the students list figures without reloading the page. The list is a
// snapshot taken when the page opens, so anything that changes money (a round
// created elsewhere, a payment recorded in a profile) leaves the row, the
// Settled/Owing chip and the profile disagreeing until the page is reloaded.
// This is what the profile sheet calls when it closes and after each action.
let refreshStudentList=null;

async function studentsPage(){
 const {data:directory,error}=await supabase.from('student_financial_directory').select('student_id,full_name,email,student_number,package_fee_minor,is_active,profile_active,net_paid_minor,outstanding_minor,has_obligations').order('student_number');
 if(error)throw error;
 let students=directory||[];
 const standing=s=>!s.has_obligations?'No obligations':Number(s.outstanding_minor)===0?'Settled':'Owing';
 const canCreate=profile.role==='super_admin'||permissionCache.manage_student_accounts===true;
 const rowHtml=s=>{const st=standing(s);const tagClass=st==='Settled'?'success':st==='Owing'?'warning':'muted';const inactive=!(s.is_active&&s.profile_active);
  return `<button type="button" class="student-row" data-detail="${s.student_id}" data-standing="${st}" data-search="${esc([s.full_name,s.email,s.student_number].join(' ').toLowerCase())}"><span class="student-row-main"><b>${esc(s.full_name||'Not linked')}</b><small>${esc(s.student_number||s.email||'—')} · <span class="standing-dot ${tagClass}"></span>${st}${inactive?' · Inactive':''}</small></span><span class="student-row-figures"><b class="student-row-amount">${money(s.outstanding_minor)}</b>${uiIcon('chevronRight')}</span></button>`;};
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">STUDENT DIRECTORY</span><h2>Students</h2><p>View student accounts, create a login, and open a financial record.</p></div><div class="detail-actions">${canCreate?'<button class="primary" type="button" id="create-student-login">Create a student login</button>':''}<span class="student-tag">${students.length} records</span></div></div><div class="panel"><div class="toolbar student-directory-toolbar"><input id="student-search" class="search" placeholder="Search by name, email or student ID…"><div class="student-standing-filter" role="group" aria-label="Filter students by standing"><button type="button" class="filter-chip active" data-standing="All">All</button><button type="button" class="filter-chip" data-standing="Settled">Settled</button><button type="button" class="filter-chip" data-standing="Owing">Owing</button></div><span class="muted-text" id="student-count">${students.length} students</span></div><div class="student-list" id="student-list">${students.map(rowHtml).join('')}</div><div class="empty-inline" id="student-empty" hidden>No students match that.</div></div><div class="student-sheet" id="student-sheet" hidden><div class="student-sheet-scrim" data-close-sheet></div><section class="student-sheet-panel" role="dialog" aria-modal="true" aria-label="Student profile"><header class="student-sheet-bar"><b>Student profile</b><button class="close-detail" type="button" data-close-sheet aria-label="Close profile">${uiIcon('close')}</button></header><div class="student-sheet-body" id="student-detail"></div></section></div>`;
 const search=$('#student-search');
 search.value=routeParams.get('search')||'';
 let activeStanding=routeParams.get('standing')||'All';
 if(!['All','Settled','Owing','No obligations'].includes(activeStanding))activeStanding='All';
 const rows=()=>[...$('#student-list').querySelectorAll('.student-row')];
 const applyFilters=()=>{
  let shown=0;
  rows().forEach(r=>{const ok=r.dataset.search.includes(search.value.trim().toLowerCase())&&(activeStanding==='All'||r.dataset.standing===activeStanding);r.hidden=!ok;if(ok)shown++;});
  $('#student-count').textContent=`${shown} of ${students.length} students`;
  $('#student-empty').hidden=shown>0;
 };
 $('#student-list').querySelectorAll('[data-standing]').forEach(b=>b.classList.toggle('active',b.dataset.standing===activeStanding));
 applyFilters();
 search.oninput=e=>{applyFilters();setRouteParam('search',e.target.value);};
 $('.student-standing-filter').querySelectorAll('[data-standing]').forEach(b=>b.onclick=()=>{activeStanding=b.dataset.standing;$('.student-standing-filter').querySelectorAll('[data-standing]').forEach(x=>x.classList.toggle('active',x===b));setRouteParam('standing',activeStanding==='All'?'':activeStanding);applyFilters();});
 $('#create-student-login')?.addEventListener('click',()=>createStudentLoginDialog(()=>studentsPage()));
 const sheet=$('#student-sheet'),scroller=document.querySelector('.main');
 let restoreScroll=0;
 const closeSheet=()=>{sheet.hidden=true;if(scroller)scroller.style.overflow='';$('#student-detail').innerHTML='';setRouteParam('student',null);if(scroller)scroller.scrollTop=restoreScroll;refreshStudentList?.();};
 const openStudent=async id=>{restoreScroll=scroller?scroller.scrollTop:0;sheet.hidden=false;if(scroller)scroller.style.overflow='hidden';$('#student-detail').innerHTML='<div class="loading-line">Loading complete student profile…</div>';await studentDetail(id,students);};
 sheet.querySelectorAll('[data-close-sheet]').forEach(b=>b.onclick=closeSheet);
 const escSheet=ev=>{if(ev.key!=='Escape'||sheet.hidden)return;if($('#portal-dialog-root')?.innerHTML)return;closeSheet();document.removeEventListener('keydown',escSheet);};
 document.addEventListener('keydown',escSheet);
 const bindRowClicks=()=>{rows().forEach(r=>r.onclick=()=>{setRouteParam('student',r.dataset.detail);openStudent(r.dataset.detail);});};
 bindRowClicks();
 const renderList=()=>{$('#student-list').innerHTML=students.map(rowHtml).join('');bindRowClicks();applyFilters();};
 refreshStudentList=async()=>{
  const {data}=await supabase.from('student_financial_directory').select('student_id,full_name,email,student_number,package_fee_minor,is_active,profile_active,net_paid_minor,outstanding_minor,has_obligations').order('student_number');
  if(!data)return;
  students=data;
  renderList();
 };
 const selectedId=routeParams.get('student');
 if(selectedId&&students.some(r=>r.student_id===selectedId))await openStudent(selectedId);
}
async function studentDetail(id,rows){
 const s=rows.find(x=>x.student_id===id);currentStudentDetail=s;const detail=$('#student-detail');
 detail.innerHTML='<div class="loading-line">Loading complete student profile…</div>';
 const [{data,error},{data:refundRows,error:refundError}]=await Promise.all([
  supabase.rpc('admin_get_student_dossier',{p_student_id:id,p_audit:true}),
  supabase.rpc('admin_student_refunds',{p_student_id:id})
 ]);
 if(error||refundError){detail.innerHTML=`<div class="empty-state">${esc(error?.message||refundError?.message)}</div>`;return;}
 // Keep the row behind the profile in step with what the profile just showed.
 refreshStudentList?.();
 await loadReviewerNames((data.proofs||[]).map(x=>x.reviewed_by));
 const st=data.student, payments=data.payments||[], obligations=data.obligations||[], proofs=data.proofs||[], refunds=refundRows||[];
 const paid=payments.filter(p=>p.status==='confirmed'||p.status==='reversal').reduce((a,p)=>a+Number(p.amount_minor),0);
 const due=obligations.reduce((a,x)=>a+Number(x.outstanding_minor||0),0);const allocatedToObligations=obligations.reduce((sum,x)=>sum+(x.allocations||[]).reduce((n,a)=>n+Number(a.amount_minor||0),0),0);const totalOwed=due+allocatedToObligations;const refunded=refunds.reduce((sum,r)=>sum+Number(r.amount_minor||0),0);const netPaid=paid-refunded;const credit=studentAvailableCreditMinor(paid,allocatedToObligations,refunded);
 const next=obligations.filter(x=>Number(x.outstanding_minor)>0).map(x=>x.obligation).sort((a,b)=>a.due_at.localeCompare(b.due_at))[0];
 detail.innerHTML=`<div class="panel detail-panel">
 <div class="panel-head"><div><span class="eyebrow">STUDENT PROFILE</span><h3>${esc(st.full_name||st.student_number||'Student')}</h3><p>${esc([st.email,st.student_number?`Student ${st.student_number}`:''].filter(Boolean).join(' · ')||'No student ID')}</p></div><div class="detail-actions">${profile?.role==='super_admin'?'<button class="small-button" id="send-welcome-email">Send welcome email</button><button class="small-button" id="reset-student-password">Generate reset link</button>':''}${profile?.role==='super_admin'?'<button class="small-button" type="button" id="send-reset-email">Send reset mail</button>':''}<button class="close-detail" id="close-detail" aria-label="Close profile">${uiIcon('close')}</button></div></div>
 <div class="metrics-grid compact five-metrics">${metric('Total to pay',money(totalOwed),'Rounds plus any late fees')}${metric('Net paid',money(netPaid),'After reversals and refunds','green')}${metric('Still to pay',money(due),'Not paid yet')}${metric('Credit',money(credit),'Money not yet used','blue')}${metric('Package fee',money(st.package_fee_minor),'Total Prom package')}</div>
 ${profile?.role==='super_admin'?`<div class="detail-actions"><span class="tag ${st.is_active&&st.account_active?'success':'muted'}">${st.is_active&&st.account_active?'Active':'Inactive'}</span><button class="small-button" id="toggle-student-active">${st.is_active&&st.account_active?'Deactivate account':'Activate account'}</button><button class="small-button" id="open-as-student">Open as student</button></div>`:'' }
 ${(()=>{const rounds=obligations.filter(x=>x.obligation.obligation_type==='instalment').sort((a,b)=>String(a.obligation.due_at).localeCompare(String(b.obligation.due_at)));if(!rounds.length)return '<h4>Deposit rounds</h4><div class="empty-inline">No deposit rounds set for this student.</div>';const rows=rounds.map(x=>{const o=x.obligation;const left=Number(x.outstanding_minor||0);const feeLeft=obligations.filter(f=>f.obligation.obligation_type==='late_fee'&&f.obligation.parent_obligation_id===o.id).reduce((sum,f)=>sum+Number(f.outstanding_minor||0),0);const paid=left<=0&&feeLeft<=0;const note=paid?'Paid':(left<=0?'Late fee still to pay':money(left)+' to pay');return `<div class="round-row"><div><b>${esc(o.description||'Deposit')}</b><span>Due ${longDate(o.due_at)}</span></div><span class="tag ${paid?'success':'pending'}">${note}</span></div>`;}).join('');const paidCount=rounds.filter(x=>Number(x.outstanding_minor||0)<=0&&!obligations.some(f=>f.obligation.obligation_type==='late_fee'&&f.obligation.parent_obligation_id===x.obligation.id&&Number(f.outstanding_minor||0)>0)).length;return `<h4>Deposit rounds</h4><p class="muted-text">${paidCount} of ${rounds.length} paid</p><div class="round-list">${rows}</div>`;})()}
 <h4>Payment history</h4>${payments.length?`<div class="table-wrap"><table><thead><tr><th>Date</th><th>Amount</th><th>Method</th><th>Reference</th><th>Status</th><th>Proof</th></tr></thead><tbody>${(()=>{const ordered=orderPaymentHistory(payments);const counts={};ordered.forEach(entry=>{const key=entry.row.payment_date||String(entry.row.created_at||'').slice(0,10);counts[key]=(counts[key]||0)+1;});return ordered.map(entry=>{const p=entry.row;const showTime=(counts[p.payment_date||String(p.created_at||'').slice(0,10)]||0)>1;const stamp=p.created_at?new Date(p.created_at):null;const when=date(p.payment_date)+(showTime&&stamp&&!Number.isNaN(stamp.getTime())?' '+stamp.toLocaleTimeString('en-GB',{hour:'2-digit',minute:'2-digit'}):'');return `<tr class="${entry.reversal?'nested-fee-row':''}"><td>${when}${entry.reversal&&entry.parent?`<small>Reverses the ${money(entry.parent.amount_minor)} payment of ${date(entry.parent.payment_date)}</small>`:''}</td><td>${money(p.amount_minor)}</td><td>${esc(titleCase(p.payment_method))}</td><td>${esc(p.payment_reference||'—')}</td><td>${esc(titleCase(p.status))}${entry.reversal?'<small>Reversed by the committee</small>':(new Set((proofs||[]).map(x=>x.resulting_payment_id).filter(Boolean)).has(p.id)?'':'<small>Recorded by the committee</small>')}</td><td>${proofCell(p,proofs)}</td></tr>`;}).join('');})()}</tbody></table></div>`:'<div class="empty-inline">No payments recorded.</div>'}
 <h4>Obligations, late fees and waiver history</h4>${obligations.length?`<div class="table-wrap"><table><thead><tr><th>Obligation</th><th>Due</th><th>Amount</th><th>Outstanding</th><th>Action</th></tr></thead><tbody>${orderedDossierObligations(obligations).map(x=>{const o=x.obligation;const ws=x.waivers||[];const waivable=waivableLateFeeAmount(x);const descendants=dossierDescendantIds(obligations,o.id);const allocated=(x.allocations||[]).reduce((sum,a)=>sum+Number(a.amount_minor||0),0);return `<tr class="${x.is_nested_fee?'nested-fee-row':''}"><td>${x.is_nested_fee?uiIcon('corner-down-right'):''}${esc(o.description)}${x.is_nested_fee?`<small>Under ${esc(x.parent_description)}</small>`:''}</td><td>${date(o.due_at)}</td><td>${money(o.amount_minor)}</td><td>${money(x.outstanding_minor)}</td><td>${o.obligation_type==='instalment'?`<button class="small-button" data-edit-student-due="${o.id}" data-due="${o.due_at}">Change deadline</button>`:o.obligation_type==='late_fee'?`${waivable>0?`<button class="small-button" data-waive-student="${o.id}" data-outstanding="${x.outstanding_minor}" data-waivable="${waivable}">Waive</button>`:''}${ws.map(w=>{const reinstated=(w.reinstatements||[]).reduce((a,r)=>a+Number(r.amount_minor),0);const net=Math.max(0,Number(w.waiver.amount_minor)-reinstated);return net>0?`<button class="small-button" data-reinstate="${w.waiver.id}" data-remainder="${net}">Reinstate</button>`:'';}).join('')}${waiverStateLine(ws)?`<div class="row-note">${waiverStateLine(ws)}</div>`:''}`:''}${(profile?.role==='super_admin'||permissionCache.edit_extra_charge_amount)&&o.obligation_type==='adjustment'?`<button class="small-button" data-edit-extra-charge="${o.id}" data-amount-minor="${o.amount_minor}">Edit amount</button>`:''}${(profile?.role==='super_admin'||permissionCache.remove_student_obligations)?`<button class="small-button danger-button" data-remove-obligation="${o.id}" data-obligation-type="${o.obligation_type}" data-outstanding="${x.outstanding_minor}" data-allocated="${allocated}" data-descendants="${descendants.length}">Remove</button>`:''}</td></tr>`}).join('')}</tbody></table></div>`:'<div class="empty-inline">No obligations.</div>'}
 <h4>Payment proofs</h4>${proofs.length?`<div class="table-wrap"><table><thead><tr><th>Submitted</th><th>Claimed</th><th>Status</th><th>Review</th></tr></thead><tbody>${proofs.map(pr=>`<tr><td>${dateTime(pr.submitted_at)}</td><td>${money(pr.claimed_amount_minor)}${proofAmountDifference(pr)}</td><td>${esc(titleCase(pr.status))}${pr.reviewed_by?`<small>${esc(reviewerLabel(pr))}</small>`:''}</td><td>${pr.status==='pending'?`<button class="small-button" data-proof="${pr.id}">Review</button>`:esc(pr.reviewer_note||'—')}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No proofs submitted.</div>'}
 <h4>Finance actions</h4><form id="individual-payment-form" class="inline-form"><div><label>Payment amount (EGP)</label><input id="individual-payment-amount" type="number" min="0.01" step="0.01" required></div><div><label>Method</label><select id="individual-payment-method"><option value="instapay">Instapay</option><option value="bank_transfer">Bank transfer</option><option value="cash">Cash</option><option value="other">Other</option></select></div><div><label>Payment date</label><input id="individual-payment-date" type="date" size="10" value="${localDateInputValue()}"></div><button class="primary" type="submit">Record payment</button></form>
 ${permissionCache.record_payments?`<h4>Extra charge for this student</h4>`:'' }
 <div class="student-finance-actions">
 ${permissionCache.record_payments?`<form id="extra-charge-form" class="inline-form"><div><label>Description</label><input id="extra-charge-description" required placeholder="e.g. Replacement uniform"></div><div><label>Amount (EGP)</label><input id="extra-charge-amount" type="number" min="0.01" step="0.01" required></div><div><label>Due date</label><input id="extra-charge-due" type="date" size="10" value="${localDateInputValue()}" required></div><div><label>Reason (kept in the log)</label><input id="extra-charge-reason" required placeholder="Why this charge is being added"></div><button class="primary" type="submit">Add obligation</button></form>`:'' }
 ${((profile?.role==='super_admin'||permissionCache.refund_student_credit)&&credit>0)?'<button class="primary" id="refund-student-credit">Refund from credit</button>':''}
 ${(profile?.role==='super_admin'||permissionCache.delete_students)?'<div class="detail-actions"><button class="small-button danger-button" id="delete-student-permanently">Delete permanently</button></div>':''}
 </div>
 <h4>Refund history</h4>${refunds.length?`<div class="table-wrap"><table><thead><tr><th>Amount</th><th>Reason</th><th>Recorded by</th><th>When</th></tr></thead><tbody>${refunds.map(r=>`<tr><td>${money(r.amount_minor)}</td><td>${esc(r.reason||'—')}</td><td>${esc(r.recorded_by_name||'Unknown user')}</td><td>${new Date(r.created_at).toLocaleString('en-GB')}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No refunds recorded.</div>'}
 </div>`;
 bindPaymentProofButtons(detail);
 $('#refund-student-credit')?.addEventListener('click',async()=>{
  const available=Number(data.available_credit_minor||0);
  const choice=await showPortalDialog({title:'Refund from student credit',description:`Available credit: ${money(available)}. The refund cannot exceed this balance.`,fields:[{name:'amount',label:'Refund amount (EGP)',type:'number',min:'0.01',max:(available/100).toFixed(2),step:'0.01'},{name:'reason',label:'Reason for refund',required:true}],submitLabel:'Record refund',danger:true});
  if(!choice)return;
  const amount=Math.round(Number(choice.amount)*100),reason=String(choice.reason||'').trim();
  if(!Number.isSafeInteger(amount)||amount<=0||amount>available||!reason){toast('Enter a valid amount within available credit and provide a reason.','error');return;}
  const button=$('#refund-student-credit');if(button){button.disabled=true;button.textContent='Recording…';}
  const {data:result,error:refundError}=await supabase.rpc('record_payment_refund',{p_student_id:id,p_amount_minor:amount,p_reason:reason});
  if(refundError){toast(refundError.message,'error');if(button){button.disabled=false;button.textContent='Refund from credit';}return;}
  await studentDetail(id,rows);
  await showPortalMessage({title:'Refund recorded',content:`<p>${money(result.amount_minor)} refunded from ${esc(st.full_name||st.student_number||'the student')}’s credit.</p><div class="summary-line"><span>Credit before</span><b>${money(result.available_credit_before_minor)}</b></div><div class="summary-line"><span>Credit after</span><b>${money(result.available_credit_after_minor)}</b></div>`});
 });
  $('#close-detail').onclick=()=>{currentStudentDetail=null;detail.innerHTML='';setRouteParam('student',null);};
 const openAsStudent=$('#open-as-student'); if(openAsStudent) openAsStudent.onclick=()=>startImpersonation(id);
 $('#toggle-student-active')?.addEventListener('click',async()=>{const active=!(st.is_active&&st.account_active);const choice=await showPortalDialog({title:active?'Reactivate student account':'Deactivate student account',description:active?`Reactivate ${st.full_name}? All existing records remain unchanged.`:`Deactivate ${st.full_name}? The account becomes inaccessible, but all financial, proof and audit records are retained.`,fields:[],submitLabel:active?'Reactivate':'Deactivate',danger:!active});if(choice===null)return;const {error}=await supabase.rpc('set_student_account_status',{p_student_id:id,p_is_active:active,p_reason:active?'Reactivated from student profile':'Deactivated from student profile'});if(error){toast(error.message,'error');return;}toast('Student account status updated.');await studentsPage();});
 $('#delete-student-permanently')?.addEventListener('click',async()=>{const confirm=await showPortalDialog({title:`Permanently delete ${st.full_name}?`,description:`This permanently removes ${st.full_name} and all attached records. Payment records, allocations, reversals, waivers and proof records go with them and cannot be recovered. Proof files and the login account are removed after the database deletion commits. If external cleanup fails, the account stays deleted from the portal and a retry job is recorded in the audit log.`,fields:[{name:'confirm_name',label:`Type ${st.full_name} to confirm`,type:'text',required:true}],submitLabel:'Delete permanently',danger:true});if(confirm===null)return;if(confirm.confirm_name.trim()!==st.full_name){toast('The typed name does not match. Nothing was deleted.','error');return;}const {data,error}=await supabase.functions.invoke('admin-delete-student',{body:{student_id:id,confirm_name:confirm.confirm_name.trim()}});if(error||data?.error){let msg=data?.error||error?.message||'Permanent deletion failed. The account was not deleted unless the database phase committed.';try{const res=error?.context;const body=res&&typeof res.clone==='function'?await res.clone().json():res&&typeof res.json==='function'?await res.json():null;if(body){msg=[body.error||msg,body.detail].filter(Boolean).join(' — ');}}catch{}toast(msg,'error');return;}if(data.status==='pending'){await showPortalMessage({title:'Student deleted; cleanup needs attention',content:`<p>${esc(st.full_name)} is no longer in the portal. External cleanup remains pending.</p><p>Cleanup job: ${esc(data.audit_id)}</p><p>${esc(data.error||'Retry from the Log page.')}</p>`});}else{toast('Student and attached records permanently deleted.');}await studentsPage();});
 $('#send-welcome-email')?.addEventListener('click',async()=>{
  const target=String(st.email||'').trim();
  if(!target){toast('This student has no email address on file.','error');return;}
  const ok=await showPortalDialog({title:'Send the welcome email?',description:`This emails ${target} the welcome message with a single-use link to set their password. Sending it again is safe: it issues a fresh link and leaves the account exactly as it is, and any older link stops working.`,fields:[],submitLabel:'Send welcome email'});
  if(ok===null)return;
  const btn=$('#send-welcome-email');if(btn){btn.disabled=true;btn.textContent='Sending…';}
  const {data,error}=await supabase.functions.invoke('student-welcome-email',{body:{user_id:st.profile_id}});
  if(btn){btn.disabled=false;btn.textContent='Send welcome email';}
  if(error||data?.error||data?.ok===false){let detail=data?.error||error?.message||'The welcome email was not sent.';try{const response=error?.context;if(response&&typeof response.clone==='function'){const body=await response.clone().json();detail=body?.error||body?.message||detail;}}catch{}toast(plainMessage(detail),'error');return;}
  await showPortalMessage({title:'Welcome email sent',content:`<p class="muted-text">The welcome message went to ${esc(data?.sent_to||target)} with a single-use link to set a password. It expires on its own and the account must choose a new password before it can use the portal.</p><label>Subject</label><div class="credential-value">${esc(data?.subject||'Your CDLS Prom 2027 student account is ready')}</div>`});
  toast('Welcome email sent.');
 });
 $('#send-reset-email')?.addEventListener('click',async()=>{
  const target=String(st.email||'').trim();
  if(!target){toast('This student has no email address on file.','error');return;}
  // A reset mail only reaches an active account, and it is useless before the
  // account is set up. Say so instead of reporting a send that cannot happen.
  if(st.is_active===false||st.account_active===false){toast('This account is deactivated, so no reset mail can be sent. Reactivate it first, then send the reset mail.','error');return;}
  const setupState=await supabase.rpc('admin_mail_dashboard');
  const setupRow=(setupState.data||[]).find(x=>x.profile_id===st.profile_id);
  const ok=await showPortalDialog({title:'Send the reset mail?',description:`This emails ${target} a single-use link to choose a new password. It does not change anything until they open it, and sending it again just issues a fresh link.`,fields:[],submitLabel:'Send reset mail'});
  if(ok===null)return;
  const btn=$('#send-reset-email');if(btn){btn.disabled=true;btn.textContent='Sending…';}
  const beforeReset=setupRow?.reset_sent_at||'';
  const {data,error}=await supabase.functions.invoke('student-password-reset',{body:{email:target}});
  if(btn){btn.disabled=false;btn.textContent='Send reset mail';}
  if(error||data?.error){toast(plainMessage(data?.error||error?.message||'The reset mail was not sent.'),'error');return;}
  const after=await supabase.rpc('admin_mail_dashboard');
  const afterRow=(after.data||[]).find(x=>x.profile_id===st.profile_id);
  if(!afterRow?.reset_sent_at||afterRow.reset_sent_at===beforeReset){toast('No reset mail went to '+target+'. Nothing was recorded as sent.','error');return;}
  toast('Reset mail sent to '+target+'.');
 });
 $('#reset-student-password')?.addEventListener('click',async()=>{const ok=await showPortalDialog({title:'Generate a student password reset link',description:`Create a single-use recovery link for ${st.full_name||st.email}. The link expires automatically under the project's Supabase Auth recovery-link expiry setting. The student will choose their own password; no password will be generated or shown.`,fields:[],submitLabel:'Generate reset link',danger:true});if(ok===null)return;const {data,error}=await supabase.functions.invoke('admin-reset-student-password',{body:{user_id:st.profile_id}});if(error||data?.error){let detail=data?.error||error?.message||'Could not generate the reset link.';try{const response=error?.context;if(response&&typeof response.clone==='function'){const body=await response.clone().json();detail=body?.error||body?.message||detail;if(body?.detail)detail+=' ('+body.detail+')';}}catch{}toast(detail,'error');return;}await showPortalMessage({title:'Single-use reset link generated',content:`<p class="muted-text">Share this link privately with ${esc(st.email)}. Supabase Auth expires it automatically. It can be redeemed once; after redemption it cannot be used again. The student must choose their own password.</p><label>Student</label><div class="credential-value">${esc(st.full_name||st.email)}</div><label>Reset link</label><div class="credential-value password-value">${esc(data.reset_url)}</div>`,copyText:data.reset_url,copyLabel:'Copy reset link'});});
 $('#individual-payment-form').onsubmit=async e=>{
  e.preventDefault();
  const form=e.currentTarget;
  // One payment per press. Without this a second press records the same money twice.
  if(form.dataset.busy==='1')return;
  const btn=form.querySelector('button[type="submit"]');
  form.dataset.busy='1';if(btn){btn.disabled=true;btn.textContent='Recording…';}
  try{
   const {error}=await supabase.rpc('record_confirmed_payment',{p_student_id:id,p_amount_minor:Math.round(Number($('#individual-payment-amount').value)*100),p_payment_method:$('#individual-payment-method').value,p_payment_date:dateFieldValue('individual-payment-date'),p_payment_reference:null,p_notes:'Recorded from student profile'});
   if(error){toast(error.message,'error');return;}
   toast('Payment recorded and allocated.');
   await studentDetail(id,rows);
  }finally{form.dataset.busy='';if(btn&&document.body.contains(btn)){btn.disabled=false;btn.textContent='Record payment';}}
 };
 $('#extra-charge-form')?.addEventListener('submit',async e=>{e.preventDefault();const b=e.submitter;b.disabled=true;const {error}=await supabase.rpc('admin_add_student_extra_charge',{p_student_id:id,p_description:$('#extra-charge-description').value.trim(),p_amount_minor:Math.round(Number($('#extra-charge-amount').value)*100),p_due_at:dateFieldValue('extra-charge-due'),p_reason:$('#extra-charge-reason').value.trim()});if(error){toast(error.message,'error');b.disabled=false;return;}toast('Extra charge added as an obligation.');await studentDetail(id,rows);});
 detail.querySelectorAll('[data-edit-student-due]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Change instalment deadline',description:'Choose the new deadline and provide a reason for the audit log.',fields:[{name:'due',label:'New deadline',type:'date',value:b.dataset.due},{name:'reason',label:'Reason'}],submitLabel:'Save deadline'});if(!v)return;const {error}=await supabase.rpc('admin_update_student_obligation_due_date',{p_student_id:id,p_obligation_id:b.dataset.editStudentDue,p_due_at:v.due,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Student deadline updated.');await studentDetail(id,rows);});
 detail.querySelectorAll('[data-waive-student]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Waive late fee',description:waiverDialogDescription(b),fields:[{name:'amount',label:'Amount to waive (EGP)',type:'number',min:'0.01',max:(Number(b.dataset.waivable||0)/100).toFixed(2),step:'0.01'},{name:'reason',label:'Reason for waiver'}],submitLabel:'Record waiver',danger:true});if(!v)return;const amount=Math.round(Number(v.amount)*100),waivable=Number(b.dataset.waivable||0);if(!Number.isFinite(amount)||amount<=0||amount>waivable){toast('Enter a waiver amount within the available late-fee balance.','error');return;}const {error}=await supabase.rpc('waive_obligation_amount',{p_obligation_id:b.dataset.waiveStudent,p_amount_minor:amount,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Student late-fee waiver recorded.');await studentDetail(id,rows);});
  detail.querySelectorAll('[data-edit-extra-charge]').forEach(b=>b.onclick=async()=>{
  const current=Number(b.dataset.amountMinor||0);
  const v=await showPortalDialog({title:'Edit extra charge amount',description:'Changing the amount does not change what the student has paid. Any money that no longer covers this charge becomes credit and pays their other charges first.',fields:[{name:'amount',label:'New amount (EGP)',type:'number',min:'0.01',step:'0.01',value:(current/100).toFixed(2)},{name:'reason',label:'Reason for amount change',required:true}],submitLabel:'Save amount'});
  if(!v)return;
  const amount=Math.round(Number(v.amount)*100),reason=String(v.reason||'').trim();
  if(!Number.isSafeInteger(amount)||amount<=0||!reason){toast('Enter a positive amount and a reason for the change.','error');return;}
  const label=b.textContent;
  b.disabled=true;b.textContent='Saving…';
  try{
   const {data,error}=await supabase.rpc('admin_update_student_extra_charge_amount',{p_obligation_id:b.dataset.editExtraCharge,p_amount_minor:amount,p_reason:reason});
   if(error){
    const message=String(error.message||'').toLowerCase();
    let friendly='We could not save this amount change. No changes were saved. Please try again; if the problem continues, contact a Super Admin.';
    if(message.includes('reason is required'))friendly='Please enter a reason for this amount change.';
    else if(message.includes('positive amount'))friendly='Enter a valid amount greater than zero.';
    else if(message.includes('only an individual extra charge'))friendly='This item is not an editable extra charge. Refresh the student profile and try again.';
    else if(message.includes('extra charge not found')||message.includes('student not found'))friendly='This student charge is no longer available. Refresh the student profile and try again.';
    toast(friendly,'error');
    return;
   }
   toast(`Extra charge updated. ${money(data?.released_allocation_minor||0)} went back to the student’s credit and now covers their other charges. What they have paid did not change.`);
   try{await studentDetail(id,rows);}
   catch{toast('The amount was saved, but the profile could not refresh. Reload this student profile to see the updated balance.','error');}
  }catch{
   toast('We could not complete the amount change. No changes were saved. Check your connection and try again; if it continues, contact a Super Admin.','error');
  }finally{
   if(b.isConnected){b.disabled=false;b.textContent=label;}
  }
 });
 detail.querySelectorAll('[data-remove-obligation]').forEach(b=>b.onclick=async()=>{
  const outstanding=Number(b.dataset.outstanding||0),allocated=Number(b.dataset.allocated||0),descendants=Number(b.dataset.descendants||0);
  const paidCase=outstanding===0&&allocated>0;
  const description=[paidCase?`This charge is already paid in full. Removing it does not touch what the student paid.${allocated>0?` The ${money(allocated)} they paid towards it becomes credit and pays any charge they still owe.`:''}`:`This charge of ${money(outstanding)} will be removed. Nothing the student has paid changes.${allocated>0?` The ${money(allocated)} they already paid towards it becomes credit and pays any charge they still owe.`:''}`,descendants>0?'Any late fees under it are removed too.':''].filter(Boolean).join(' ');
  const v=await showPortalDialog({title:'Remove obligation',description,fields:[{name:'reason',label:'Reason for removal',required:true}],submitLabel:'Remove obligation',danger:true});
  if(!v)return;
  const reason=v.reason.trim();if(!reason){toast('A reason is required.','error');return;}
  const {data,error}=await supabase.rpc('admin_remove_student_obligation',{p_obligation_id:b.dataset.removeObligation,p_reason:reason});
  if(error){toast(error.message,'error');return;}
  const count=Number(data?.removed_obligation_count||1);
  toast(`Removed ${count} charge${count===1?'':'s'}. ${money(data?.released_allocation_net_minor||0)} went back to the student’s credit, and ${money(data?.reallocated_to_other_obligations_minor||0)} of it now covers their other charges. What they have paid did not change.`);
  await studentDetail(id,rows);
 });
 detail.querySelectorAll('[data-reinstate]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Reinstate waived amount',description:`${money(b.dataset.remainder)} of this late fee is still waived. Enter how much to put back and why.`,fields:[{name:'amount',label:'Amount to reinstate (EGP)',type:'number',min:'0.01',step:'0.01'},{name:'reason',label:'Reason for reinstatement'}],submitLabel:'Reinstate amount'});if(!v)return;const {error}=await supabase.rpc('reinstate_obligation_waiver',{p_waiver_id:b.dataset.reinstate,p_amount_minor:Math.round(Number(v.amount)*100),p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Waiver reinstatement recorded.');await studentDetail(id,rows);});
 detail.querySelectorAll('[data-proof]').forEach(b=>b.onclick=()=>{const pr=proofs.find(x=>x.id===b.dataset.proof);reviewProof(pr);});
}
async function startImpersonation(studentId){
 const {data:sessionId,error}=await supabase.rpc('start_student_impersonation',{p_student_id:studentId});
 if(error){toast(error.message,'error');return;}
 impersonation={sessionId,studentId};navigateRoute('today',{view:null,student:null,obligation:null},{replace:true});await loadTab();
}
async function stopImpersonation(){
 if(!impersonation)return;const {error}=await supabase.rpc('end_student_impersonation',{p_session_id:impersonation.sessionId});
 if(error){toast(error.message,'error');return;}
 impersonation=null;toast('Exited student view.');navigateRoute('students');
}
function proofUploadPanel(prefillMinor=0){return `<div class="panel"><div class="panel-head"><div><h3>Submit a payment proof</h3><p>Upload a receipt or transfer confirmation. It will remain pending until the committee reviews it.</p></div></div><form id="proof-upload-form" class="proof-form"><div class="proof-fields"><div><label>Amount paid (EGP)</label><input id="proof-amount" type="number" min="0.01" step="0.01" placeholder="e.g. 1500" value="${prefillMinor>0?(prefillMinor/100).toFixed(2):''}" required></div><div><label>Receipt / screenshot</label><input id="proof-file" type="file" accept="image/*,application/pdf" required></div></div><label>Note (optional)</label><input id="proof-student-note" placeholder="Transfer reference or extra details"><button class="primary" type="submit">Submit proof ${uiIcon('arrow-right')}</button><p class="muted-text">Accepted: image or PDF, up to 10 MB.</p></form></div>`;}
function attachProofUpload(asAdmin){
 const form=$('#proof-upload-form');if(!form)return;
 form.onsubmit=async e=>{e.preventDefault();const btn=form.querySelector('button[type="submit"]');const file=$('#proof-file').files[0];const amount=Number($('#proof-amount').value);if(!file){toast('Choose the receipt photo or PDF first.','error');return;}if(!amount||amount<=0){toast('Type the amount that was paid, in EGP.','error');return;}
 if(file.size>10*1024*1024){toast('File must be 10 MB or smaller.','error');return;}
 btn.disabled=true;btn.textContent='Uploading…';const targetId=asAdmin?impersonation.studentId:student.id;const safeName=file.name.replace(/[^a-zA-Z0-9._-]/g,'_');const path=`${targetId}/${Date.now()}_${safeName}`;
 const {error:uploadError}=await supabase.storage.from('payment-proofs').upload(path,file,{upsert:false,contentType:file.type||'application/octet-stream'});
 if(uploadError){toast(uploadError.message,'error');btn.disabled=false;btn.textContent='Submit proof';return;}
 const rpc=asAdmin?'admin_submit_payment_proof':'submit_payment_proof';const args=asAdmin?{p_claimed_amount_minor:Math.round(amount*100),p_storage_path:path,p_student_note:$('#proof-student-note').value||null}:{p_claimed_amount_minor:Math.round(amount*100),p_storage_path:path,p_student_note:$('#proof-student-note').value||null};
 const {error}=await supabase.rpc(rpc,args);if(error){await supabase.storage.from('payment-proofs').remove([path]);toast(error.message,'error');btn.disabled=false;btn.textContent='Submit proof';return;}
 toast('Payment proof submitted for review.');if(asAdmin){await loadTab();}else{navigateRoute('payments');}
 };
}
async function impersonatedStudentTab(){
 const studentId=impersonation.studentId;
 const [d,pay,directory]=await Promise.all([
  studentData(studentId),
  loadPaymentSettings(),
  supabase.rpc('admin_student_directory')
 ]);
 const row=(directory.data||[]).find(x=>x.student_id===studentId)||{};
 const name=row.full_name||row.student_number||'Student';
 const banner=`<div class="impersonation-banner"><div><b>Viewing as ${esc(name)}</b><small>This is the student's own page. Every action here is recorded under your Super Admin identity.</small></div><button id="exit-student-view" type="button">Exit Student View ×</button></div>`;
 $('.content').innerHTML=banner+studentHomeHtml(d,pay,{studentId,firstName:name});
 attachStudentProofUpload(studentId,true);
 $('#exit-student-view').onclick=stopImpersonation;
}

async function proofsPage(){
 const {data:proofs,error}=await supabase.from('payment_proofs').select('*').order('submitted_at',{ascending:false});if(error)throw error;
 const {data:directory}=await supabase.rpc('admin_student_directory');const map={};(directory||[]).forEach(st=>map[st.student_id]=st);
 // Optional reconciliation context enriches filenames with the round/obligation
 // when an approved proof has already produced an allocated payment.
 const [paymentsResult,allocationsResult,obligationsResult,roundsResult]=await Promise.all([
  supabase.from('payments').select('id,student_id,payment_date'),
  supabase.from('payment_allocations').select('payment_id,obligation_id'),
  supabase.from('obligations').select('id,student_id,deposit_round_id,obligation_type,description,parent_obligation_id'),
  supabase.from('deposit_rounds').select('id,name')
 ]);
 const paymentsById=Object.fromEntries((paymentsResult.data||[]).map(p=>[p.id,p]));
 const obligationsById=Object.fromEntries((obligationsResult.data||[]).map(o=>[o.id,o]));
 const roundsById=Object.fromEntries((roundsResult.data||[]).map(r=>[r.id,r]));
 const allocationsByPayment=new Map();
 (allocationsResult.data||[]).forEach(a=>{if(!allocationsByPayment.has(a.payment_id))allocationsByPayment.set(a.payment_id,[]);allocationsByPayment.get(a.payment_id).push(a);});
 paymentProofById.clear();
 const enriched=(proofs||[]).map(p=>{
  const targets=(allocationsByPayment.get(p.resulting_payment_id)||[]).map(a=>obligationsById[a.obligation_id]).filter(Boolean);
  const target=targets.find(o=>o.obligation_type==='late_fee')||targets[0];
  const round=target?.deposit_round_id?roundsById[target.deposit_round_id]:null;
  const context=target?.obligation_type==='late_fee'?'Late fee · '+(target.description||'Fee'):round?.name||target?.description||'Payment proof';
  const studentInfo=map[p.student_id]||{};
  const proof={...p,student_name:studentInfo.full_name||studentInfo.student_number||'Student',student_number:studentInfo.student_number||'',context_label:context};
  paymentProofById.set(proof.id,proof);
  return proof;
 });
 await loadReviewerNames(enriched.map(p=>p.reviewed_by));
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">PAYMENT REVIEW</span><h2>Payment proofs</h2><p>Verify submitted proof before it becomes a confirmed payment.</p></div><span class="student-tag">${enriched.filter(p=>p.status==='pending').length} pending</span></div><div class="panel"><div class="toolbar"><select id="proof-filter" class="select"><option value="all">All statuses</option><option value="pending">Pending</option><option value="approved">Approved</option><option value="rejected">Rejected</option></select></div><div class="table-wrap"><table><thead><tr><th>Student</th><th>Submitted</th><th>Claimed amount</th><th>Status</th><th>Action</th></tr></thead><tbody id="proof-rows">${enriched.map(p=>`<tr data-status="${p.status}"><td><b>${esc(p.student_name)}</b><small>${esc(p.student_number||'')}</small></td><td>${dateTime(p.submitted_at)}</td><td>${money(p.claimed_amount_minor)}${proofAmountDifference(p)}</td><td><span class="tag ${p.status==='approved'?'success':p.status==='rejected'?'danger':'pending'}">${titleCase(p.status)}</span>${p.reviewed_by?`<small>${esc(reviewerLabel(p))}</small>`:''}</td><td><div class="proof-actions"><button class="small-button" type="button" data-open-proof="${p.id}">View</button><button class="small-button" type="button" data-download-proof="${p.id}">Download</button>${p.status==='pending'&&(permissionCache.approve_proofs||permissionCache.reject_proofs)?`<button class="small-button" data-review="${p.id}">Review</button>`:''}</div></td></tr>`).join('')}</tbody></table></div></div><div id="proof-modal"></div>`;
 const proofFilter=$('#proof-filter');proofFilter.value=['all','pending','approved','rejected'].includes(routeParams.get('status'))?routeParams.get('status'):'all';
 const applyProofFilter=value=>$('#proof-rows').querySelectorAll('tr').forEach(tr=>tr.hidden=value!=='all'&&tr.dataset.status!==value);
 applyProofFilter(proofFilter.value);
 $('#proof-filter').onchange=e=>{applyProofFilter(e.target.value);setRouteParam('status',e.target.value==='all'?null:e.target.value,{replace:false});};
 $('#proof-rows').querySelectorAll('[data-review]').forEach(b=>b.onclick=()=>reviewProof(enriched.find(p=>p.id===b.dataset.review)));
 bindPaymentProofButtons();
}
async function reviewProof(p){
 const modal=$('#proof-modal');
 modal.innerHTML=`<div class="modal-backdrop"><div class="modal"><div class="panel-head"><div><span class="eyebrow">PROOF REVIEW</span><h3>Review submitted payment</h3></div><button class="close-detail" id="modal-close">✕</button></div><p class="muted-text">Claimed amount: <b>${money(p.claimed_amount_minor)}</b></p><label for="review-approved-amount">Approved amount (EGP)</label><input id="review-approved-amount" type="number" min="0.01" step="0.01" required value="${(Number(p.claimed_amount_minor)/100).toFixed(2)}"><p class="muted-text">Submitted ${dateTime(p.submitted_at)}</p>${p.student_note?`<div class="note-box">${esc(p.student_note)}</div>`:''}<div class="proof-actions"><button class="small-button" type="button" data-open-proof="${p.id}">View uploaded proof</button><button class="small-button" type="button" data-download-proof="${p.id}">Download proof</button></div><label>Payment method</label><select id="review-method" class="select"><option value="instapay">Instapay</option><option value="bank_transfer">Bank transfer</option><option value="cash">Cash</option><option value="other">Other</option></select><label>Payment date</label><input id="review-date" type="date" value="${localDateInputValue()}"><label>Payment reference</label><input id="review-note" placeholder="Optional transfer reference"><label>Reviewer note</label><input id="reviewer-note" placeholder="Reason, if you approve more than the student claimed"><p class="muted-text">A reviewer note is only needed when the approved amount is more than the student claimed.</p><div class="modal-actions">${permissionCache.reject_proofs?'<button class="danger-button" id="reject-proof">Reject proof</button>':''}${permissionCache.approve_proofs?'<button class="primary" id="approve-proof">Approve & record payment</button>':''}</div></div></div>`;
 bindPaymentProofButtons(modal);
 $('#modal-close').onclick=()=>modal.innerHTML='';
 $('#approve-proof')?.addEventListener('click',async()=>{const b=$('#approve-proof');const approvedAmount=Number($('#review-approved-amount').value);if(!Number.isFinite(approvedAmount)||approvedAmount<=0){toast('Enter a valid approved amount greater than zero.','error');return;}b.disabled=true;b.textContent='Approving…';const {error}=await supabase.rpc('approve_payment_proof',{p_proof_id:p.id,p_payment_method:$('#review-method').value,p_payment_date:dateFieldValue('review-date'),p_payment_reference:$('#review-note').value||null,p_reviewer_note:$('#reviewer-note')?.value||null,p_approved_amount_minor:Math.round(approvedAmount*100)});if(error){toast(error.message,'error');b.disabled=false;b.textContent='Approve & record payment';return;}toast('Proof approved and payment recorded.');await proofsPage();});
 $('#reject-proof')?.addEventListener('click',async()=>{const v=await showPortalDialog({title:'Reject payment proof',description:'A reason is required and will be recorded in the audit log.',fields:[{name:'reason',label:'Reason for rejection'}],submitLabel:'Reject proof',danger:true});if(!v)return;const {error}=await supabase.rpc('reject_payment_proof',{p_proof_id:p.id,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Proof rejected.');await proofsPage();});
}
async function committeeActivity(id,rows){
 const person=(rows||[]).find(u=>u.id===id)||{};
 const root=$('#committee-activity');
 if(!root)return;
 const closeButton=`<button class="close-detail" type="button" data-close-activity aria-label="Close">${uiIcon('close')}</button>`;
 const close=()=>{root.innerHTML='';};
 root.innerHTML='<div class="loading-line">Loading activity…</div>';
 const {data,error}=await supabase.from('audit_logs').select('id,action_key,entity_type,entity_id,reason,created_at,impersonated_student_id,before_data,after_data').eq('actor_user_id',id).order('created_at',{ascending:false}).limit(200);
 if(error){root.innerHTML=`<div class="panel detail-panel"><div class="panel-head"><div><h3>${esc(person.full_name||'Committee member')}</h3><p>Activity could not be loaded.</p></div>${closeButton}</div><div class="empty-inline">This activity could not be loaded right now. Please try again.</div></div>`;root.querySelector('[data-close-activity]').onclick=close;root.scrollIntoView({behavior:'smooth',block:'start'});return;}
 const logs=data||[];
 const [students,profiles]=await Promise.all([supabase.from('students').select('id,student_number,profile_id'),supabase.from('profiles').select('id,full_name')]);
 const profileById=Object.fromEntries(((profiles&&profiles.data)||[]).map(p=>[p.id,p]));
 const studentById=Object.fromEntries(((students&&students.data)||[]).map(st=>[st.id,{...st,...profileById[st.profile_id]}]));
 const label=x=>{const ref=x.entity_id||'';if(x.entity_type==='student'){const st=studentById[ref];return st?`${st.full_name||'Student'}${st.student_number?' · Student '+st.student_number:''}`:`Deleted student${(x.after_data?.full_name||x.before_data?.full_name)?' · '+(x.after_data?.full_name||x.before_data?.full_name):''}`;}if(x.entity_type==='profile'){const p=profileById[ref];return p?.full_name||x.after_data?.full_name||x.before_data?.full_name||'Deleted account';}if(x.entity_type==='committee_account'){return x.before_data?.full_name||'Deleted committee account';}const typeName=titleCase(x.entity_type||'record');if(!ref)return typeName;return /^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(ref)?`${typeName} · ${ref.slice(0,8)}`:`${typeName} · ${ref}`;};
 const counts={};logs.forEach(x=>{counts[x.action_key]=(counts[x.action_key]||0)+1;});
 const top=Object.entries(counts).sort((a,b)=>b[1]-a[1]).slice(0,6);
 root.innerHTML=`<div class="panel detail-panel"><div class="panel-head"><div><h3>${esc(person.full_name||'Committee member')}</h3><p>${esc(titleCase(person.role||'committee_member'))} · ${esc(person.email||'—')} · ${person.is_active===false?'Deactivated':'Active'}</p></div>${closeButton}</div><div class="metrics-grid compact">${metric('Recorded actions',String(logs.length),logs.length>=200?'Most recent 200 shown':'Every recorded action')}${metric('Last activity',logs.length?new Date(logs[0].created_at).toLocaleDateString():'None','Most recent entry','blue')}${metric('Action types',String(top.length),'Distinct kinds of action')}${metric('Account',person.is_active===false?'Deactivated':'Active','Sign-in access',person.is_active===false?'':'green')}</div>${top.length?`<div class="toolbar">${top.map(([key,n])=>`<span class="tag muted">${esc(titleCase(key))} · ${n}</span>`).join(' ')}</div>`:''}<div class="table-wrap">${logs.length?`<table><thead><tr><th>When</th><th>Action</th><th>Entity</th><th>Reason</th><th>Context</th></tr></thead><tbody>${logs.map(x=>`<tr><td>${dateTime(x.created_at)}</td><td><b>${esc(actionLabel(x.action_key))}</b></td><td>${esc(label(x))}</td><td>${esc(x.reason||'—')}</td><td>${x.impersonated_student_id?'<span class="tag muted">Student session</span>':''}</td></tr>`).join('')}</tbody></table>`:'<div class="empty-inline">No recorded activity for this account yet.</div>'}</div></div>`;
 root.querySelector('[data-close-activity]').onclick=close;
 root.scrollIntoView({behavior:'smooth',block:'start'});
}

async function accountsPage(mode='all'){
 const [directory,committee]=await Promise.all([(mode!=='committee'&&profile.role==='super_admin')?supabase.rpc('admin_student_directory'):Promise.resolve({data:[],error:null}),supabase.from('profiles').select('id,full_name,email,role,is_active,created_at').in('role',['committee_member','super_admin']).order('full_name')]);
 if(directory.error)throw directory.error;if(committee.error)throw committee.error;
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">SUPER ADMIN CONTROL</span><h2>Accounts</h2><p>${mode==='committee'?'Create committee logins. Student logins are created from Students.':'Create logins. New accounts receive a temporary password and must change it at first sign-in.'}</p></div><div class="detail-actions">${(profile.role==='super_admin'||permissionCache.manage_student_accounts===true)?'<button class="small-button" type="button" id="create-student-login-access">Create a student login</button>':''}<span class="student-tag">${((directory.data||[]).length+(committee.data||[]).length)===1?'1 account':((directory.data||[]).length+(committee.data||[]).length)+' accounts'}</span></div></div><div class="panel"><div class="panel-head"><div><h3>Create an account</h3><p>A temporary password is shown once, and has to be changed at the first sign-in.</p></div></div><form id="create-account-form" class="finance-form"><div><label>Full name</label><input id="account-name" required placeholder="e.g. Sim Committee"></div><div><label>Email address</label><input id="account-email" type="email" required placeholder="name@example.com"></div><div><label>Account type</label><select id="account-role" class="select">${mode==='committee'?'<option value="committee_member">Committee member</option>':'<option value="student">Student</option><option value="committee_member">Committee member</option>'}</select></div>${mode==='committee'?'':'<div class="student-only"><label>Student number</label><input id="account-student-number" placeholder="e.g. 2027-001"></div><div class="student-only"><label>Package fee (EGP)</label><input id="account-package" type="number" min="0.01" step="0.01" value="8500"></div>'}<button class="primary" type="submit">Create account</button></form></div>${mode==='committee'?'':`<div class="panel"><div class="panel-head"><div><h3>Student accounts</h3><p>Linked student records and login status.</p></div></div>${(directory.data||[]).length?`<div class="table-wrap"><table><thead><tr><th>Name</th><th>Email</th><th>Student number</th><th>Status</th><th>Actions</th></tr></thead><tbody>${directory.data.map(s=>`<tr><td><b>${esc(s.full_name||'—')}</b></td><td>${esc(s.email||'—')}</td><td>${esc(s.student_number||'—')}</td><td><span class="tag ${s.is_active&&s.profile_active?'success':'muted'}">${s.is_active&&s.profile_active?'Active':'Inactive'}</span></td><td>—</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No student accounts yet.</div>'}</div>`}<div class="panel"><div class="panel-head"><div><h3>Committee and administrator accounts</h3><p>People who can use this workspace. The last remaining Super Admin cannot be deleted.</p></div></div>${(committee.data||[]).length?`<div class="table-wrap"><table><thead><tr><th>Name</th><th>Email</th><th>Status</th><th>Created</th><th>Activity</th><th>Actions</th></tr></thead><tbody>${committee.data.map(u=>`<tr><td><b>${esc(u.full_name)}</b><small>${esc(titleCase(u.role))}</small></td><td>${esc(u.email||'—')}</td><td><span class="tag ${u.is_active?'success':'muted'}">${u.is_active?'Active':'Inactive'}</span></td><td>${date(String(u.created_at||'').slice(0,10))}</td><td>${profile.role==='super_admin'?`<button class="small-button" data-committee-activity="${u.id}">Activity</button>`:'<span class="tag muted">—</span>'}</td><td class="row-actions">${u.is_active?(u.id===session.user.id?'<span class="tag muted">Current account</span>':(profile.role==='super_admin'||(permissionCache.delete_committee_accounts&&u.role==='committee_member'))?`${(profile.role==='super_admin'||permissionCache.manage_committee_accounts)&&u.id!==profile.id?`<button class="small-button" data-reset-committee="${u.id}" data-name="${esc(u.full_name)}" data-email="${esc(u.email||'')}">Reset</button> <button class="small-button" data-email-reset="${u.id}" data-name="${esc(u.full_name)}" data-email="${esc(u.email||'')}">Reset mail</button> <button class="small-button" data-revoke-sessions="${u.id}" data-name="${esc(u.full_name)}">Sign out</button> `:''}<button class="small-button danger-button" data-delete-committee="${u.id}" data-name="${esc(u.full_name)}" data-email="${esc(u.email||'')}" data-role="${esc(u.role)}">Delete</button>${(profile.role==='super_admin'||permissionCache.manage_committee_accounts)&&u.id!==session.user.id?` <button class="small-button" data-toggle-committee="${u.id}" data-active="true" data-name="${esc(u.full_name)}">Pause</button>`:''}`:'<span class="tag muted">No delete access</span>'):`${profile.role==='super_admin'&&u.id!==session.user.id?`<span class="tag muted">Inactive</span> <button class="small-button" data-toggle-committee="${u.id}" data-active="false" data-name="${esc(u.full_name)}">Reactivate</button>`:'<span class="tag muted">Inactive</span>'}`}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No committee accounts yet.</div>'}</div><div id="credential-modal"></div><div id="committee-activity"></div>`;
 const roleSelect=$('#account-role');if(profile.role!=='super_admin')$('#create-account-form')?.closest('.panel')?.remove();if(roleSelect){const toggleStudent=()=>$('.content').querySelectorAll('.student-only').forEach(el=>el.hidden=roleSelect.value!=='student');roleSelect.onchange=toggleStudent;toggleStudent();
 $('.content').querySelectorAll('[data-toggle-committee]').forEach(b=>b.onclick=async()=>{
 const activating=b.dataset.active==='false';
 const v=await showPortalDialog({title:(activating?'Reactivate ':'Deactivate ')+b.dataset.name,description:activating?'Access is restored with the same password. Their records and audit history were not touched.':'This account will not be able to sign in, and every action it attempts will be refused, until it is reactivated. Its record, audit history and everything it recorded stay intact.',fields:[{name:'reason',label:'Reason'}],submitLabel:activating?'Reactivate':'Deactivate',danger:!activating});
 if(!v)return;
 const reason=String(v.reason||'').trim(); if(!reason){toast('A reason is required.','error');return;}
 const {error}=await supabase.rpc('admin_set_committee_active',{p_profile_id:b.dataset.toggleCommittee,p_is_active:activating,p_reason:reason});
 if(error){toast(error.message,'error');return;}
 toast(activating?'Committee account reactivated.':'Committee account deactivated.');
 await accountsPage(mode);
 });
 $('.content').querySelectorAll('[data-committee-activity]').forEach(b=>b.onclick=()=>committeeActivity(b.dataset.committeeActivity,committee.data));
 $('.content').querySelectorAll('[data-email-reset]').forEach(b=>b.onclick=async()=>{
  const target=String(b.dataset.email||'').trim();
  if(!target){toast('That account has no email address on file.','error');return;}
  const ok=await showPortalDialog({title:'Send the reset mail?',description:`This emails ${target} the committee reset message with a single-use link to set a new password. The temporary password and the copyable link are untouched.`,fields:[],submitLabel:'Send reset mail'});
  if(ok===null)return;
  const label=b.textContent;b.disabled=true;b.textContent='Sending…';
  const {data,error}=await supabase.functions.invoke('admin-account-link',{body:{user_id:b.dataset.emailReset,send:true,reset:true}});
  b.disabled=false;b.textContent=label;
  if(error||data?.error){toast(plainMessage(data?.error||error?.message||'The reset mail was not sent.'),'error');return;}
  if(data?.emailed)toast('Reset mail sent to '+target+'.');
  else toast('The reset mail did not send'+(data?.error?': '+data.error:''),'error');
  await accountsPage(mode);
 });
$('.content').querySelectorAll('[data-reset-committee]').forEach(b=>b.onclick=async()=>{
  b.disabled=true;
  const {data,error}=await supabase.rpc('admin_reset_committee_password',{p_profile_id:b.dataset.resetCommittee});
  if(error){b.disabled=false;toast(error.message,'error');return;}
  // The temporary password only works if it reaches them. A one-time link is the
  // other way in, and it is the only one that works when the password is lost
  // again before they sign in, so issue both at once.
  let link=null,linkError=null;
  try{
   const result=await supabase.functions.invoke('admin-account-link',{body:{user_id:b.dataset.resetCommittee}});
   link=result.data?.reset_url||null;
   linkError=result.error?.message||result.data?.error||null;
  }catch(err){linkError=String(err&&err.message||err);}
  b.disabled=false;
  await showPortalMessage({
    title:'New password generated',
    content:`<p class="muted-text">A new password has been generated for ${esc(data.full_name||b.dataset.name)} (${esc(data.email||b.dataset.email)}) and written to the account. Copy it now: it is shown once and cannot be retrieved again. If it is lost, reset the password again.</p><label>Email</label><div class="credential-value">${esc(data.email||b.dataset.email)}</div><label>New password</label><div class="credential-value password-value">${esc(data.password)}</div>${link?`<label>One-time sign-in link</label><div class="credential-value password-value">${esc(link)}</div><p class="muted-text">Either one gets them in. The link lets them choose their own password, works once, and expires on its own.</p>`:`<p class="muted-text">The one-time link could not be created just now${linkError?': '+esc(linkError):''}. The temporary password above still works.</p>`}`,
    copyText:link?('Email: '+(data.email||b.dataset.email)+'\nTemporary password: '+data.password+'\nOne-time link: '+link):data.password,
    copyLabel:link?'Copy credentials and link':'Copy password'
  });
  toast('Password reset. Share the new password or the one-time link with them privately.');
 });
 $('.content').querySelectorAll('[data-revoke-sessions]').forEach(b=>b.onclick=async()=>{
  const confirmed=await showPortalDialog({title:'Revoke sessions for '+b.dataset.name,description:'Every sign-in that already exists for this account is ended. The password stays the same and they can sign in again straight away, but any device that is signed in now has to sign in again.',fields:[],submitLabel:'Revoke sessions',danger:true});
  if(confirmed===null)return;
  b.disabled=true;
  const {data,error}=await supabase.rpc('admin_revoke_user_sessions',{p_user_id:b.dataset.revokeSessions});
  b.disabled=false;
  if(error){toast(error.message,'error');return;}
  toast(`Sessions revoked for ${b.dataset.name}: ${data??0} ended.`);
 });
 $('.content').querySelectorAll('[data-delete-committee]').forEach(b=>b.onclick=async()=>{
  const name=b.dataset.name,email=b.dataset.email,role=b.dataset.role;
  const v=await showPortalDialog({
   title:'Permanently remove login?',
   description:`This removes the login for ${name} (${email}), so they can no longer sign in, and removes their account record. Their payments, receipts and the record of what they did stay in place, and the log keeps their name. This cannot be undone. A reason and the exact full name are required.`,
   fields:[{name:'confirm_name',label:`Type the full name exactly: ${name}`,required:true},{name:'reason',label:'Reason for deleting this account',required:true}],
   submitLabel:'Delete login permanently',danger:true
  });
  if(!v)return;
  if(v.confirm_name!==name){toast('The typed full name does not match exactly. Nothing changed.','error');return;}
  if(!v.reason.trim()){toast('A deletion reason is required. Nothing changed.','error');return;}
  b.disabled=true;
  const {data,error}=await supabase.functions.invoke('admin-delete-committee-account',{body:{user_id:b.dataset.deleteCommittee,confirm_name:v.confirm_name,reason:v.reason.trim()}});
  if(error||data?.error){toast(data?.error||error?.message||'Committee account deletion failed.','error');b.disabled=false;return;}
  toast('Login and profile deleted. Financial history and audit record retained.');
  await accountsPage(mode);
 });
 
 $('#create-student-login-access')?.addEventListener('click',()=>createStudentLoginDialog(()=>accountsPage(mode)));
 $('#create-account-form').onsubmit=async e=>{
  e.preventDefault();
  const b=e.submitter,originalLabel=b.textContent;
  b.disabled=true;b.textContent='Creating account…';
  const role=roleSelect.value;
  const payload={full_name:$('#account-name').value.trim(),email:$('#account-email').value.trim(),role,student_number:role==='student'?$('#account-student-number').value.trim():undefined,package_fee_minor:role==='student'?Math.round(Number($('#account-package').value)*100):undefined};
  let timeoutId;
  try{
   const result=await Promise.race([
    supabase.functions.invoke('admin-create-account',{body:payload}),
    new Promise((_,reject)=>{timeoutId=setTimeout(()=>reject(new Error('The account request timed out while waiting for a response.')),30000);})
   ]);
   const {data,error}=result;
   if(error||data?.error){
    let detail=data?.error||error?.message||'Account creation failed.',stage='';
    try{
     const response=error?.context;
     const body=response&&typeof response.clone==='function'?await response.clone().json():response&&typeof response.json==='function'?await response.json():null;
     detail=body?.error||body?.message||detail;stage=body?.stage||'';
     if(body?.detail)detail+=' ('+body.detail+')';
    }catch{}
    toast(stage?detail+' [Stage: '+stage+']':detail,'error');
    return;
   }
   if(!data?.success||!data?.temporary_password){
    toast('The server may have created this account, but did not return its credentials. The account list is being refreshed. Do not retry until you confirm whether the account exists.','error');
    await accountsPage(mode);
    return;
   }
   // Creating the account sends nothing. The link is generated so it can be shown
   // in the dialog; the mail leaves only when the button is pressed.
   let setup=null;
   if(role==='committee_member'&&data.user_id){
    try{
     const linkResult=await supabase.functions.invoke('admin-account-link',{body:{user_id:data.user_id}});
     setup={url:linkResult.data?.reset_url||null,emailed:false,error:linkResult.data?.error||linkResult.error?.message||null};
    }catch(err){setup={url:null,emailed:false,error:String(err&&err.message||err)};}
   }
   // Same order as the student dialog: note, email, password, link, then the buttons.
   const setupNote=role==='committee_member'?`<div class="notice">Nothing has been sent yet. Share the password or the one-time link below, or press Send setup email and it will go to ${esc(data.email)} once.</div>`:'';
   const setupLink=role==='committee_member'?(setup&&setup.url?`<label>One-time setup link</label><div class="credential-value password-value">${esc(setup.url)}</div>`:setup&&setup.error?`<p class="muted-text">The one-time link could not be created just now: ${esc(setup.error)}</p>`:''):'';
   const setupSend=role==='committee_member'?`<button class="small-button" type="button" id="resend-setup-mail">Send setup email</button>`:'';
   let studentLink=null;
   if(role==='student'&&data.user_id){
    try{const linkResult=await supabase.functions.invoke('admin-account-link',{body:{user_id:data.user_id}});studentLink=linkResult.data?.reset_url||null;}catch{}
   }
   const studentNote=role==='student'?`<div class="notice">Nothing has been sent yet. Share the password or the one-time link below, or press Send welcome email and it will go to ${esc(data.email)} once.</div>`:'';
   const studentLinkBlock=role==='student'&&studentLink?`<label>One-time sign-in link</label><div class="credential-value password-value">${esc(studentLink)}</div>`:'';
   const studentSend=role==='student'?`<button class="small-button" id="send-welcome-from-create">Send welcome email</button>`:'';
   const modal=$('#credential-modal');
   modal.innerHTML='<div class="modal-backdrop"><div class="modal"><div class="panel-head"><div><span class="eyebrow">ACCOUNT CREATED</span><h3>Temporary login credentials</h3></div></div>'+setupNote+studentNote+'<label>Email</label><div class="credential-value">'+esc(data.email)+'</div><label>Temporary password</label><div class="credential-value password-value">'+esc(data.temporary_password)+'</div>'+setupLink+studentLinkBlock+'<div id="resend-setup-result"></div><div id="send-welcome-result"></div><div class="modal-actions">'+setupSend+studentSend+'<button class="small-button" id="copy-credentials">Copy credentials</button><button class="primary" id="close-credentials">Done</button></div></div></div>';
   $('#send-welcome-from-create')?.addEventListener('click',async e=>{
    const b=e.currentTarget;const label=b.textContent;b.disabled=true;b.textContent='Sending…';
    const host=$('#send-welcome-result');
    try{
     const res=await supabase.functions.invoke('student-welcome-email',{body:{user_id:data.user_id}});
     const problem=res.error||res.data?.error;
     host.innerHTML=problem?`<div class="notice warning">${esc(problem.message||problem)}</div>`:`<div class="notice">Welcome email sent to ${esc(res.data?.sent_to||data.email)}. It is safe to send again; each send issues a fresh link.</div>`;
    }catch(err){host.innerHTML=`<div class="notice warning">${esc(err?.message||String(err))}</div>`;}
    b.disabled=false;b.textContent=label;
   });
   $('#resend-setup-mail')?.addEventListener('click',async e=>{
    const b=e.currentTarget;const label=b.textContent;b.disabled=true;b.textContent='Sending…';
    const host=$('#resend-setup-result');
    try{
     const res=await supabase.functions.invoke('admin-account-link',{body:{user_id:data.user_id,send:true}});
     const problem=res.error||res.data?.error;
     host.innerHTML=problem?`<div class="notice warning">${esc(problem.message||problem)}</div>`:`<div class="notice">${res.data?.emailed?`Setup email sent to ${esc(res.data?.email||data.email)}.`:`The setup email did not send${res.data?.error?': '+esc(res.data.error):''}.`}</div>`;
    }catch(err){host.innerHTML=`<div class="notice warning">${esc(err?.message||String(err))}</div>`;}
    b.disabled=false;b.textContent=label;
   });
   $('#copy-credentials').onclick=async()=>{
    try{await navigator.clipboard.writeText('Email: '+data.email+'\nTemporary password: '+data.temporary_password+(setup&&setup.url?'\nOne-time link: '+setup.url:''));toast('Credentials copied.');}
    catch{toast('Clipboard access was unavailable.','error');}
   };
   $('#close-credentials').onclick=async()=>{
    const backdrop=modal.querySelector('.modal-backdrop');
    if(backdrop){backdrop.style.pointerEvents='none';backdrop.remove();}
    modal.style.pointerEvents='none';
    modal.remove();
    await accountsPage(mode);
   };
  }catch(error){
   console.error('admin-create-account request did not return a readable response',error);
   toast('No readable response was received. Refreshing the account list. Do not retry until you confirm whether the account was created.','error');
   try{await accountsPage(mode);}
   catch(refreshError){toast('Could not refresh the account list: '+(refreshError?.message||'Unknown error'),'error');}
  }finally{
   clearTimeout(timeoutId);
   if(b.isConnected){b.disabled=false;b.textContent=originalLabel;}
  }
 };
}



}

// A page that reads the ledger takes seconds; show the same frame it will land in
// so the screen is never empty and the heading does not move when the data arrives.
function moneyLoadingState(title,blurb){
 const host=document.querySelector('.content');
 if(!host)return;
 host.innerHTML=`<div class="welcome-row"><div><span class="eyebrow">MONEY</span><h2>${esc(title)}</h2><p>${esc(blurb)}</p></div></div><div class="panel money-skeleton" aria-busy="true"><div class="panel-head"><div><h3>Loading</h3><p>Reading the ledger. This takes a few seconds.</p></div></div><div role="status" aria-live="polite" class="money-skeleton-rows"><span></span><span></span><span></span><span></span><span></span><span></span></div></div>`;
}

async function financePage(){
 moneyLoadingState('Rounds and payments','Set the deposit rounds, record payments, and handle late fees.');
 const keys=['view_students','view_financial_records','record_payments','create_deposit_rounds','waive_late_fees','reverse_payments','edit_payment_schedule','delete_deposit_rounds'];
 const allowed={};for(const k of keys){const {data}=await supabase.rpc('has_permission',{required_permission:k});allowed[k]=profile.role==='super_admin'||data===true;}
 let directory=[];if(allowed.view_students){const {data,error}=await supabase.rpc('admin_student_directory');if(error)throw error;directory=data||[];}
 const names=Object.fromEntries(directory.map(s=>[s.student_id,s]));
 const dossierCache=new Map();
 if(allowed.view_financial_records){
   await Promise.all(directory.map(async s=>{
     const {data,error}=await supabase.rpc('admin_get_student_dossier',{p_student_id:s.student_id,p_audit:false});
     if(error)throw error;
     dossierCache.set(s.student_id,{data,error:null});
   }));
 }
 const [rounds,payments,obligations,allocations,graceSetting]=await Promise.all([
  supabase.from('deposit_rounds').select('*').order('sequence_no'),
  allowed.view_financial_records?supabase.from('payments').select('*').order('payment_date',{ascending:false}).limit(100):Promise.resolve({data:[],error:null}),
  allowed.view_financial_records?supabase.from('obligations').select('*').order('due_at',{ascending:false}):Promise.resolve({data:[],error:null}),
  allowed.view_financial_records?supabase.from('payment_allocations').select('*'):Promise.resolve({data:[],error:null}),
  profile.role==='super_admin'?supabase.from('settings').select('setting_value').eq('setting_key','global_deadline_extension_date').maybeSingle():Promise.resolve({data:null,error:null})
 ]);
 for(const x of [rounds,payments,obligations,allocations,graceSetting])if(x.error)throw x.error;
 const currentGraceDate=graceSetting.data?.setting_value||null;
  const reversedPaymentIds=new Set((payments.data||[]).filter(p=>p.reverses_payment_id).map(p=>p.reverses_payment_id));
 const financeProofs=[...dossierCache.values()].flatMap(x=>x.data?.proofs||[]);
 const lateFees=allowed.view_financial_records? (await Promise.all((obligations.data||[]).filter(ob=>ob.obligation_type==='late_fee').map(async ob=>{
   let dossier=dossierCache.get(ob.student_id)?.data;
   if(!dossier){const {data,error}=await supabase.rpc('admin_get_student_dossier',{p_student_id:ob.student_id,p_audit:false});if(error)throw error;dossier=data;}
   const detail=(dossier?.obligations||[]).find(x=>x.obligation?.id===ob.id);
   if(!detail)throw new Error('Could not find late-fee obligation in the authorized student dossier.');
   const paid=(detail.allocations||[]).reduce((sum,a)=>sum+Number(a.amount_minor||0),0);
   const waived=(detail.waivers||[]).reduce((sum,w)=>sum+Math.max(0,Number(w.waiver?.amount_minor||0)-(w.reinstatements||[]).reduce((n,r)=>n+Number(r.amount_minor||0),0)),0);
   return {...ob,paid,waived,remaining:Math.max(0,Number(detail.outstanding_minor||0)),waivable:Math.max(0,Number(ob.amount_minor||0)-waived),parent_description:(obligations.data||[]).find(parent=>parent.id===ob.parent_obligation_id)?.description||'Deposit'};
 })).then(rows=>rows.filter(o=>o.waivable>0))):[];
 const activeDirectory=directory.filter(s=>s.is_active);
 const studentOptions=directory.map(s=>`<option value="${s.student_id}">${esc([s.full_name||s.student_number||'Student',s.student_number||''].filter(Boolean).join(' · '))}</option>`).join('');
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">MONEY</span><h2>Rounds and payments</h2><p>Set the deposit rounds, record payments, and handle late fees.</p></div></div>
 ${profile.role==='super_admin'||permissionCache.view_reports?`<div class="panel"><div class="panel-head"><div><h3>Downloads</h3><p>Get the whole money picture in one workbook, or the raw rows as a backup. Passwords are never included.</p></div></div><div class="detail-actions">${permissionCache.export_financial_data?`<button class="primary" id="export-workbook">Export Excel workbook</button><button class="small-button" id="export-csv">Export CSV files</button><button class="small-button" id="export-proofs-zip">Download proof archive</button>`:`<p class="muted-text">Exports are restricted. A super admin can download the workbook, the CSV files and the proof archive.</p>`}</div></div>`:''}
 ${profile.role==='super_admin'?`<div class="panel"><div class="panel-head"><div><h3>Move every open deadline</h3><p>Every instalment that is still open moves to the new date. No late fee is added before that date, and everything already recorded stays as it is.</p></div></div><form id="global-extension-form" class="inline-form"><div class="global-extension-date-field"><label>New deadline</label><input id="global-extension-date" type="date" size="10" required></div><div class="global-extension-reason-field"><label>Reason</label><input id="global-extension-reason" required placeholder="Why it is moving"></div><button class="primary" type="submit">Move deadlines</button></form>
 <p class="global-extension-helper">${currentGraceDate?'Deadlines currently sit at '+esc(longDate(currentGraceDate)):'No extended deadline is set.'}</p></div>`:''}
 ${allowed.create_deposit_rounds?`<div class="panel"><div class="panel-head"><div><h3>Create deposit round</h3><p>One round system for all payment types. Audience defaults to every active student.</p></div></div><form id="round-form" class="finance-form"><div><label>Round name</label><input id="round-name" required placeholder="e.g. Second instalment"></div><div><label>Amount per student (EGP)</label><input id="round-amount" type="number" min="0.01" step="0.01" required placeholder="e.g. 1500"></div><div><label>Due date</label><input id="round-due" type="date" size="10" value="${localDateInputValue()}" required></div><div><label>Late fee (EGP)</label><input id="round-late" type="number" min="0" step="0.01" value="0"></div><div class="wide-field"><label>Description (optional)</label><input id="round-description" placeholder="Details visible to students"></div><div><label for="round-audience-mode">Audience</label><select id="round-audience-mode" class="select"><option value="all" selected>Everyone (default)</option><option value="selected">Selected students</option></select></div><div id="round-audience-list" class="wide-field round-audience-list" hidden>${activeDirectory.map(st=>`<label class="round-audience-option"><input type="checkbox" data-round-create-student value="${st.student_id}"><span><b>${esc(st.full_name||st.student_number||'Student')}</b><small>${esc(st.student_number||'')}</small></span></label>`).join('')}</div><div class="wide-field"><label>Reason (kept in the log)</label><input id="round-reason" required placeholder="Why is this round being created?"></div><button class="primary" type="submit">Create round</button></form></div>`:''}
 ${allowed.record_payments&&allowed.view_students?`<div class="panel"><div class="panel-head"><div><h3>Record a payment</h3><p>Use this for cash, a bank transfer, or money a student paid you directly.</p></div></div><form id="record-payment-form" class="finance-form"><div><label>Student</label><select id="payment-student" class="select" required>${studentOptions}</select></div><div><label>Amount (EGP)</label><input id="payment-amount" type="number" min="0.01" step="0.01" required></div><div><label>Method</label><select id="payment-method" class="select"><option value="instapay">Instapay</option><option value="bank_transfer">Bank transfer</option><option value="cash">Cash</option><option value="other">Other</option></select></div><div><label>Payment date</label><input id="payment-date" type="date" size="10" value="${localDateInputValue()}" required></div><div><label>Reference</label><input id="payment-reference" placeholder="Optional transaction reference"></div><div><label>Notes</label><input id="payment-notes" placeholder="Optional internal note"></div><button class="primary" type="submit">Record payment</button></form></div>`:''}

 ${allowed.waive_late_fees?`<div class="panel"><div class="panel-head"><div><h3>Late-fee waivers</h3><p>Waive a late fee, whether it is still owed or already paid. Any money that covered it becomes credit for the student.</p></div></div>${lateFees.length?`<div class="table-wrap"><table><thead><tr><th>Student</th><th>Deposit</th><th>Late fee</th><th>Due date</th><th>Outstanding</th><th>Available to waive</th><th></th></tr></thead><tbody>${lateFees.map(o=>`<tr class="nested-fee-row"><td>${esc(names[o.student_id]?.full_name||names[o.student_id]?.student_number||'Student')}</td><td><b>${esc(o.parent_description)}</b></td><td>${uiIcon('corner-down-right')} ${esc(o.description)}</td><td>${date(o.due_at)}</td><td>${money(o.remaining)}</td><td>${money(o.waivable)}</td><td><button class="small-button" data-waive="${o.id}" data-outstanding="${o.remaining}" data-waivable="${o.waivable}">Waive</button></td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No late fees available to waive.</div>'}</div>`:''}
 ${allowed.reverse_payments?`<div class="panel"><div class="panel-head"><div><h3>Recent confirmed payments</h3><p>Reversals preserve the original payment and require a reason.</p></div></div>${(payments.data||[]).filter(p=>p.status==='confirmed').length?`<div class="table-wrap"><table><thead><tr><th>Student</th><th>Date</th><th>Method</th><th>Amount</th><th>Proof</th><th></th></tr></thead><tbody>${(payments.data||[]).filter(p=>p.status==='confirmed').map(p=>`<tr><td>${esc(names[p.student_id]?.full_name||names[p.student_id]?.student_number||'Student')}</td><td>${date(p.payment_date)}</td><td>${titleCase(p.payment_method)}</td><td>${money(p.amount_minor)}</td><td>${proofCell(p,financeProofs)}</td><td>${reversedPaymentIds.has(p.id)?'<span class="tag muted">Reversed</span>':`<button class="small-button" data-reverse="${p.id}">Reverse</button>`}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No confirmed payments found.</div>'}</div>`:''}
 <div class="panel"><div class="panel-head"><div><h3>Deposit rounds</h3><p>Current schedule.</p></div></div>${rounds.data?.length?`<div class="table-wrap"><table><thead><tr><th>Round</th><th>Audience</th><th>Due date</th><th>Amount</th><th>Late fee</th><th>Status</th><th></th></tr></thead><tbody>${rounds.data.map(r=>`<tr><td><b>${esc(r.name)}</b><small>${esc(r.description||'')}</small></td><td><span class="tag ${(r.audience_mode||'all')==='all'?'success':'muted'}">${(r.audience_mode||'all')==='all'?'Everyone':'Selected'}</span></td><td>${date(r.due_at)}</td><td>${money(r.amount_minor)}</td><td>${money(r.late_fee_minor)}</td><td><span class="tag ${r.is_active?'success':'muted'}">${r.is_active?'Active':'Inactive'}</span></td><td><div class="detail-actions">${allowed.edit_payment_schedule?`${allowed.edit_payment_schedule?`<button class="small-button" data-edit-round="${r.id}">Edit</button>`:''}`:''}${profile.role==='super_admin'?`<button class="small-button" data-edit-round-audience="${r.id}">Audience</button>`:''}${(profile.role==='super_admin'||allowed.delete_deposit_rounds)?`<button class="small-button danger-button" data-delete-round="${r.id}">Delete</button>`:''}</div></td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No deposit rounds created yet.</div>'}</div>`;
 $('#round-audience-mode')?.addEventListener('change',e=>{const list=$('#round-audience-list');if(list)list.hidden=e.target.value!=='selected';});
  $('#round-form')?.addEventListener('submit',async e=>{e.preventDefault();const b=e.submitter;const mode=$('#round-audience-mode').value;const studentIds=[...$('.content').querySelectorAll('[data-round-create-student]:checked')].map(input=>input.value);if(mode==='selected'&&!studentIds.length){toast('Select at least one student for this round.','error');return;}const reason=$('#round-reason').value.trim();if(!reason){toast('A reason is required.','error');return;}b.disabled=true;const {error}=await supabase.rpc('create_deposit_round',{p_name:$('#round-name').value.trim(),p_amount_minor:Math.round(Number($('#round-amount').value)*100),p_due_at:dateFieldValue('round-due'),p_late_fee_minor:Math.round(Number($('#round-late').value||0)*100),p_description:$('#round-description').value.trim()||null,p_sequence_no:null,p_allow_over_package_fee:false,p_audience_mode:mode,p_student_ids:studentIds,p_reason:reason});if(error){toast(error.message,'error');b.disabled=false;return;}toast('Deposit round created for its selected audience; available credit was allocated.');await financePage();});
 $('#record-payment-form')?.addEventListener('submit',async e=>{e.preventDefault();const b=e.submitter;b.disabled=true;const {error}=await supabase.rpc('record_confirmed_payment',{p_student_id:$('#payment-student').value,p_amount_minor:Math.round(Number($('#payment-amount').value)*100),p_payment_method:$('#payment-method').value,p_payment_date:dateFieldValue('payment-date'),p_payment_reference:$('#payment-reference').value||null,p_notes:$('#payment-notes').value||null});if(error){toast(error.message,'error');b.disabled=false;return;}toast('Payment recorded and allocated.');await financePage();});
 bindPaymentProofButtons();
  $('.content').querySelectorAll('[data-waive]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Waive late fee',description:waiverDialogDescription(b),fields:[{name:'amount',label:'Amount to waive (EGP)',type:'number',min:'0.01',max:(Number(b.dataset.waivable||0)/100).toFixed(2),step:'0.01'},{name:'reason',label:'Reason for waiver'}],submitLabel:'Record waiver',danger:true});if(!v)return;const amount=Math.round(Number(v.amount)*100),waivable=Number(b.dataset.waivable||0);if(!Number.isFinite(amount)||amount<=0||amount>waivable){toast('Enter a waiver amount within the available late-fee balance.','error');return;}const {error}=await supabase.rpc('waive_obligation_amount',{p_obligation_id:b.dataset.waive,p_amount_minor:amount,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Late fee waiver recorded.');await financePage();});
 bindPaymentProofButtons();
 $('.content').querySelectorAll('[data-reverse]').forEach(b=>b.onclick=async()=>{const v=await showPortalDialog({title:'Reverse confirmed payment',description:'This action is permanent. Enter a reason for the audit log.',fields:[{name:'reason',label:'Reason for reversal'}],submitLabel:'Reverse payment',danger:true});if(!v)return;const {error}=await supabase.rpc('reverse_confirmed_payment',{p_payment_id:b.dataset.reverse,p_reason:v.reason.trim()});if(error){toast(error.message,'error');return;}toast('Payment reversal recorded.');await financePage();});
 $('.content').querySelectorAll('[data-edit-round]').forEach(b=>b.onclick=async()=>{
  const r=rounds.data.find(x=>x.id===b.dataset.editRound);if(!r)return;
  const roundDueDate=String(r.due_at||'').slice(0,10);
  const ownDeadlineCount=new Set((obligations.data||[]).filter(o=>o.deposit_round_id===r.id&&o.obligation_type==='instalment'&&String(o.due_at||'').slice(0,10)!==roundDueDate).map(o=>o.student_id)).size;
  const v=await showPortalDialog({title:'Edit deposit round',description:'Late fees already assessed keep their amount; a change here applies to fees assessed after this edit.',fields:[{name:'name',label:'Round name',value:r.name},{name:'description',label:'Description',value:r.description||'',required:false},{name:'amount',label:'Amount per student (EGP)',type:'number',min:'0.01',step:'0.01',value:(Number(r.amount_minor)/100).toFixed(2)},{name:'due',label:'Due date',type:'date',value:roundDueDate,hint:value=>value===roundDueDate?'':`${ownDeadlineCount} ${ownDeadlineCount===1?'student has':'students have'} their own deadline and will move to this date.`},{name:'fee',label:'Late fee (EGP)',type:'number',min:'0',step:'0.01',value:(Number(r.late_fee_minor)/100).toFixed(2)},{name:'reason',label:'Reason for editing'}],submitLabel:'Save round'});if(!v)return;
  const {error}=await supabase.rpc('edit_deposit_round',{p_round_id:r.id,p_name:v.name.trim(),p_description:v.description.trim(),p_amount_minor:Math.round(Number(v.amount)*100),p_due_at:v.due,p_late_fee_minor:Math.round(Number(v.fee)*100),p_reason:v.reason.trim()});
  if(error){toast(error.message,'error');return;}toast('Payment round updated.');await financePage();
 });
  $('.content').querySelectorAll('[data-edit-round-audience]').forEach(b=>b.onclick=async()=>{
  const r=rounds.data.find(x=>x.id===b.dataset.editRoundAudience);if(!r)return;
  const {data,error}=await supabase.rpc('admin_get_deposit_round_audience',{p_round_id:r.id});
  if(error){toast(error.message,'error');return;}
  const v=await showRoundAudienceDialog({title:'Edit audience · '+r.name,description:'Adding a student adds this round to their charges, and any credit they already have pays it first. Removing a student takes this round off their charges and turns what covered it back into credit. What everyone has paid does not change, even when this round was already paid.',students:directory,selectedIds:data?.student_ids||[],mode:data?.audience_mode||r.audience_mode||'all'});
  if(!v)return;
  const result=await supabase.rpc('admin_update_deposit_round_audience',{p_round_id:r.id,p_audience_mode:v.audience_mode,p_student_ids:v.student_ids,p_reason:v.reason});
  if(result.error){toast(result.error.message,'error');return;}
  const d=result.data||{};
  toast('Audience updated. '+(d.added_count||0)+' added, '+(d.removed_count||0)+' removed. Paid totals unchanged.');
  await financePage();
 });
$('.content').querySelectorAll('[data-delete-round]').forEach(b=>b.onclick=async()=>{
  const r=rounds.data.find(x=>x.id===b.dataset.deleteRound);if(!r)return;
  const v=await showPortalDialog({
   title:'Delete deposit round: '+r.name+'?',
   description:'This removes the round and its obligations, including late fees. Money already paid is not refunded or deleted: payment and reversal records stay exactly as recorded. Allocations against this round are removed and returned to each student’s available credit. Student paid totals and Statement money-in/money-out lines do not change.',
   fields:[{name:'reason',label:'Reason for deletion',required:true}],
   submitLabel:'Delete round',danger:true
  });
  if(!v)return;
  const {data,error}=await supabase.rpc('admin_delete_deposit_round',{p_round_id:r.id,p_reason:v.reason.trim()});
  if(error){toast(error.message,'error');return;}
  toast('Round deleted. '+data.obligation_count+' charges removed; '+money(data.allocation_net_minor_returned_to_credit)+' went back to credit.');
  await financePage();
 });
 $('#global-extension-form')?.addEventListener('submit',async e=>{e.preventDefault();const b=e.submitter;if(!await showPortalDialog({title:'Confirm global deadline extension',description:`Extend all active instalment deadlines through ${dateFieldValue('global-extension-date')}? Existing payments and assessed fees will remain in the ledger.`,fields:[],submitLabel:'Extend deadlines',danger:true}))return;b.disabled=true;const {data,error}=await supabase.rpc('set_global_deadline_extension',{p_new_deadline:dateFieldValue('global-extension-date'),p_reason:$('#global-extension-reason').value.trim()});if(error){toast(error.message,'error');b.disabled=false;return;}toast(`Global extension saved. ${data||0} active rounds updated.`);await financePage();});
 async function fetchExport(){const {data,error}=await supabase.rpc('admin_export_financial_data');if(error)throw error;const {data:recorders,error:recordersError}=await supabase.rpc('admin_export_recorder_names');if(recordersError)throw recordersError;data.recorder_names=recorders||{};return data;}
 function downloadBlob(blob,name){const u=URL.createObjectURL(blob),a=document.createElement('a');a.href=u;a.download=name;a.rel='noopener';document.body.appendChild(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(u),30000);}
 function rowsCsv(rows){if(!rows?.length)return '';const keys=[...new Set(rows.flatMap(x=>Object.keys(x)))];return [keys.join(','),...rows.map(row=>keys.map(k=>{let v=row[k];if(v&&typeof v==='object')v=JSON.stringify(v);return '"'+String(v??'').replace(/"/g,'""')+'"';}).join(','))].join('\r\n');}
 $('#export-csv')?.addEventListener('click',async()=>{try{const d=await fetchExport();for(const [k,v] of Object.entries(d)){const rows=Array.isArray(v)?v:(v&&typeof v==='object'?[v]:[]);downloadBlob(new Blob([rowsCsv(rows)],{type:'text/csv;charset=utf-8'}),`prom-2027-${k}.csv`);}toast('CSV exports generated.');}catch(e){toast(e.message,'error');}});
 $('#export-workbook')?.addEventListener('click',async()=>{
   try{
    const d=await fetchExport();
    await loadReviewerNames((d.proofs||[]).map(p=>p.reviewed_by));
    const ExcelJSModule=await import('https://esm.sh/exceljs@4.4.0');
    const ExcelJS=ExcelJSModule.default||ExcelJSModule;
    const wb=new ExcelJS.Workbook();
    wb.creator='CDLS Prom 2027 Payment Portal';
    wb.subject='Reconciled Prom finance export';
    wb.title='CDLS Prom 2027 Finance';
    wb.created=new Date();
    const students=d.students||[],studentTotals=d.student_totals||[],obligationRows=d.obligation_financials||[];
    const rounds=d.rounds||[],payments=d.payments||[],proofs=d.proofs||[],refunds=d.refunds||[],allocations=d.allocations||[];
    const moneyTotals=Array.isArray(d.money_totals)?d.money_totals:[d.money_totals||{}];
    const studentById=Object.fromEntries(students.map(x=>[x.student_id,x]));
    const roundById=Object.fromEntries(rounds.map(x=>[x.id,x]));
    const refundsByStudent=Object.fromEntries(students.map(st=>[st.student_id,refunds.filter(r=>r.student_id===st.student_id).reduce((sum,r)=>sum+Number(r.amount_minor||0),0)]));
    const obligationById=new Map(obligationRows.map(x=>[x.obligation.id,x]));
    const studentRows=studentTotals.map(x=>({
     Student:x.name||studentById[x.student_id]?.name||'Student',
     'Student number':x.student_number||'',
     'Package fee (EGP)':Number(x.package_fee_minor||0)/100,
     'Total obligations (EGP)':Number(x.total_obligations_minor||0)/100,
     'Net paid (EGP)':Number(x.net_paid_minor||0)/100,
     'Net collected (EGP)':Number(x.net_collected_minor??Number(x.net_paid_minor||0))/100,
     'Outstanding (EGP)':Number(x.outstanding_minor||0)/100,
     'Available credit (EGP)':Number(x.available_credit_minor||0)/100
    }));
    const obligationSheetRows=obligationRows.map(x=>{
     const o=x.obligation,student=studentById[o.student_id]||{};
     return {
      Student:student.name||student.student_number||o.student_id,
      'Student number':student.student_number||'',
      Deposit:o.deposit_round_id?(roundById[o.deposit_round_id]?.name||'Deposit'):(o.obligation_type==='adjustment'?'Extra charge':'—'),
      Obligation:o.description,Type:o.obligation_type,'Due date':o.due_at,
      'Original amount (EGP)':Number(o.amount_minor||0)/100,
      'Active waiver (EGP)':Number(x.net_waived_minor||0)/100,
      'Net allocated (EGP)':Number(x.allocated_minor||0)/100,
      'Outstanding (EGP)':Number(x.outstanding_minor||0)/100
     };
    });
    const paymentRows=payments.map(p=>{
     const targets=allocations.filter(a=>a.payment_id===p.id).map(a=>obligationById.get(a.obligation_id)?.obligation).filter(Boolean);
     const labels=[...new Set(targets.map(o=>o.deposit_round_id?roundById[o.deposit_round_id]?.name||'Deposit':o.description))];
     return {Date:p.payment_date,Student:studentById[p.student_id]?.name||studentById[p.student_id]?.student_number||p.student_id,'Amount (EGP)':Number(p.amount_minor||0)/100,Method:p.payment_method,Status:p.status,'Allocation targets':labels.join(', ')||'Unallocated','Recorded by':d.recorder_names?.[p.recorded_by]||'Unknown user'};
    });
    const proofRows=proofs.map(p=>({Student:studentById[p.student_id]?.name||p.student_id,'Submitted at':p.submitted_at,'Claimed amount (EGP)':Number(p.claimed_amount_minor||0)/100,Status:p.status,'Reviewed by':p.reviewed_by?(reviewerNames.get(p.reviewed_by)||'Committee member'):'','Reviewed at':p.reviewed_at?new Date(p.reviewed_at).toLocaleString('en-GB',{day:'2-digit',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit'}):'','Review note':p.reviewer_note||'','Proof access':'Open proofs from the Payment Portal.'}));
    const refundRows=refunds.map(r=>({Student:studentById[r.student_id]?.name||studentById[r.student_id]?.student_number||r.student_id,'Amount (EGP)':Number(r.amount_minor||0)/100,Reason:r.reason||'','Recorded by':r.recorded_by_name||d.recorder_names?.[r.recorded_by]||'Unknown user','Refunded at':r.created_at}));
    const moneyInMinor=payments.filter(p=>p.status==='confirmed').reduce((sum,p)=>sum+Number(p.amount_minor||0),0);
    const moneyOutMinor=payments.filter(p=>p.status==='reversal').reduce((sum,p)=>sum+Math.abs(Number(p.amount_minor||0)),0)+refunds.reduce((sum,r)=>sum+Number(r.amount_minor||0),0);
    const netMinor=moneyInMinor-moneyOutMinor;
    const roundTotals=new Map();
    for(const item of obligationRows){
     const o=item.obligation;
     if(!o.deposit_round_id)continue;
     if(!roundTotals.has(o.deposit_round_id))roundTotals.set(o.deposit_round_id,{obligations:0,allocated:0,waived:0,outstanding:0,students:new Set()});
     const total=roundTotals.get(o.deposit_round_id);
     total.obligations+=Number(o.amount_minor||0);
     total.allocated+=Number(item.allocated_minor||0);
     total.waived+=Number(item.net_waived_minor||0);
     total.outstanding+=Number(item.outstanding_minor||0);
     total.students.add(o.student_id);
    }
    const summaryRows=[
     {Section:'Totals',Item:'Money in','Money in (EGP)':moneyInMinor/100},
     {Section:'Totals',Item:'Money out','Money out (EGP)':moneyOutMinor/100},
     {Section:'Totals',Item:'Net','Net (EGP)':netMinor/100},
     {Section:'Totals',Item:'Students count',Students:students.length},
     ...rounds.map(round=>{
      const total=roundTotals.get(round.id)||{obligations:0,allocated:0,waived:0,outstanding:0,students:new Set()};
      return {Section:'Rounds',Item:round.name,'Obligations (EGP)':total.obligations/100,'Allocated (EGP)':total.allocated/100,'Waived (EGP)':total.waived/100,'Outstanding (EGP)':total.outstanding/100,Students:total.students.size,Details:[round.due_at?'Due '+String(round.due_at).slice(0,10):'',round.is_active===false?'Inactive':''].filter(Boolean).join(' · ')};
     })
    ];
    const dateHeaders=new Set(['Date','Due date','Submitted at','Refunded at']);
    const currencyFormat='#,##0.00';
    const makeSheet=(name,headers,rows)=>{
     const ws=wb.addWorksheet(name);
     ws.columns=headers.map(header=>({header,key:header}));
     const normalized=rows.map(row=>{
      const result={};
      for(const header of headers){
       const value=row[header];
       if(dateHeaders.has(header)&&value){
        const parsed=value instanceof Date?value:new Date(value);
        result[header]=Number.isNaN(parsed.getTime())?value:parsed;
       }else result[header]=value??null;
      }
      return result;
     });
     ws.addRows(normalized);
     ws.views=[{state:'frozen',ySplit:1,topLeftCell:'A2',activePane:'bottomLeft'}];
     ws.autoFilter={from:{row:1,column:1},to:{row:Math.max(1,ws.rowCount),column:headers.length}};
     const headerRow=ws.getRow(1);
     headerRow.height=24;
     headerRow.eachCell(cell=>{
      cell.font={bold:true,color:{argb:'FFFFFFFF'}};
      cell.fill={type:'pattern',pattern:'solid',fgColor:{argb:'FF17365D'}};
      cell.alignment={vertical:'middle',wrapText:true};
      cell.border={bottom:{style:'thin',color:{argb:'FF10243F'}}};
     });
     for(let rowNumber=2;rowNumber<=ws.rowCount;rowNumber++){
      const row=ws.getRow(rowNumber);
      row.eachCell(cell=>{
       cell.alignment={vertical:'top',wrapText:true};
       if(rowNumber%2===0)cell.fill={type:'pattern',pattern:'solid',fgColor:{argb:'FFF1F5F9'}};
      });
     }
     headers.forEach((header,index)=>{
      const column=ws.getColumn(index+1);
      const isDate=dateHeaders.has(header);
      const isCurrency=/\(EGP\)$/.test(header);
      if(isDate)column.numFmt='dd mmm yyyy';
      else if(isCurrency)column.numFmt=currencyFormat;
      else if(header==='Students')column.numFmt='#,##0';
      let width=Math.max(12,header.length+2);
      for(let rowNumber=2;rowNumber<=ws.rowCount;rowNumber++){
       const value=ws.getCell(rowNumber,index+1).value;
       const display=value instanceof Date?'00 mmm 0000':value===null||value===undefined?'':String(value);
       width=Math.max(width,display.length+2);
      }
      column.width=Math.min(52,width);
     });
     return ws;
    };
    makeSheet('Summary',['Section','Item','Money in (EGP)','Money out (EGP)','Net (EGP)','Students','Obligations (EGP)','Allocated (EGP)','Waived (EGP)','Outstanding (EGP)','Details'],summaryRows);
    makeSheet('Students',['Student','Student number','Package fee (EGP)','Total obligations (EGP)','Net paid (EGP)','Net collected (EGP)','Outstanding (EGP)','Available credit (EGP)'],studentRows);
    makeSheet('Obligations',['Student','Student number','Deposit','Obligation','Type','Due date','Original amount (EGP)','Active waiver (EGP)','Net allocated (EGP)','Outstanding (EGP)'],obligationSheetRows);
    makeSheet('Payments',['Date','Student','Amount (EGP)','Method','Status','Allocation targets','Recorded by'],paymentRows);
    makeSheet('Refunds',['Student','Amount (EGP)','Reason','Recorded by','Refunded at'],refundRows);
    makeSheet('Proofs',['Student','Submitted at','Claimed amount (EGP)','Status','Reviewed by','Reviewed at','Review note','Proof access'],proofRows);
    const bytes=await wb.xlsx.writeBuffer();
    downloadBlob(new Blob([bytes],{type:'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'}),'cdls-prom-2027-finance.xlsx');
    toast('Reconciled finance workbook generated.');
   }catch(e){toast(e.message,'error');}
  });
 $('#export-proofs-zip')?.addEventListener('click',async()=>{try{const d=await fetchExport();const JSZip=await loadZipLibrary();if(!JSZip)throw new Error('The zip library could not be loaded. Nothing was exported.');const zip=new JSZip();const folder=zip.folder('payment-proofs');const proofs=d.proofs||[];const missing=[];let added=0;for(const pr of proofs){const {data,error}=await supabase.storage.from(pr.storage_bucket||'payment-proofs').createSignedUrl(pr.storage_path,300);if(error){missing.push(pr.id);continue;}const res=await fetch(data.signedUrl);if(!res.ok){missing.push(pr.id);continue;}folder.file(`${pr.student_id}/${pr.id}`,await res.blob());added++;}if(!added&&missing.length){toast(`No proof file could be downloaded: ${missing.length} ${missing.length===1?'file is':'files are'} missing from storage. Nothing was exported.`,'error');return;}downloadBlob(await zip.generateAsync({type:'blob'}),'cdls-prom-2027-payment-proofs.zip');if(missing.length)toast(`Archive downloaded with ${added} of ${proofs.length} proofs. ${missing.length} ${missing.length===1?'file was':'files were'} missing from storage and ${missing.length===1?'is':'are'} not in it.`,'error');else toast(`Proof archive downloaded with all ${added} proofs.`);}catch(e){toast(e.message,'error');}});

}

function plainStatementDescription(text){const raw=String(text||'').trim();const map={'Automatic: instalment overdue again':'Late fee added: the deposit was still unpaid after its deadline','Automatic: instalment no longer overdue':'Late fee removed: the deposit was paid after all','Waiver reinstatement':'A waived amount was put back'};if(map[raw])return map[raw];const stripped=raw.replace(/\s*[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\s*$/i,'').trim();if(/^approved proof$/i.test(stripped))return 'Approved from a payment proof';return stripped||raw;}
// The Statement is read by people, so a line says what kind of movement it was,
// never the free-text note an action happened to carry. Notes hold committee
// shorthand, record identifiers and test language; none of that belongs on a
// statement. A charge keeps its own name, because that is what the student was
// charged for.
function statementEntryLabel(entry){
 const type=String(entry.type||'');
 const note=String(entry.description||'');
 if(type==='payment')return /proof/i.test(note)?'Payment approved from a proof':'Payment received';
 if(type==='payment_reversal')return 'Payment reversed';
 if(type==='payment_refund'||type==='refund')return 'Refunded to the student';
 if(type==='waiver')return 'Amount waived';
 if(type==='waiver_reinstatement')return 'Amount put back';
 if(type==='obligation'){
  const name=note.replace(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi,' ').replace(/\s+/g,' ').replace(/^[\s:–-]+|[\s:–-]+$/g,'').trim();
  const internal=/\b(test|qa|repro|reversal-fix|dummy|sample|todo|fixme)\b/i.test(name)||name.length>70;
  return name&&!internal?name:'Charge added';
 }
 return 'Entry';
}
function statementTypeLabel(type){
 const labels={payment:'Payment',payment_reversal:'Payment reversed',payment_refund:'Refund',refund:'Refund',obligation:'Charge added',waiver:'Amount waived',waiver_reinstatement:'Amount put back'};
 return labels[type]||titleCase(String(type||'entry'));
}
// Dates are typed and read day-first: dd/mm/yyyy. A native date input takes its
// format from the browser's own locale, not the page, so it cannot be trusted to
// read day-first; these fields are plain text with a strict check instead.
function ddmm(iso){
 const m=/^(\d{4})-(\d{2})-(\d{2})$/.exec(String(iso||'').slice(0,10));
 return m? m[3]+'/'+m[2]+'/'+m[1] : '';
}
function isoFromDdmm(text){
 const m=/^(\d{1,2})\/(\d{1,2})\/(\d{4})$/.exec(String(text||'').trim());
 if(!m) return null;
 const d=Number(m[1]), mo=Number(m[2]), y=Number(m[3]);
 const probe=new Date(Date.UTC(y,mo-1,d));
 if(probe.getUTCFullYear()!==y||probe.getUTCMonth()!==mo-1||probe.getUTCDate()!==d) return null;
 return y+'-'+String(mo).padStart(2,'0')+'-'+String(d).padStart(2,'0');
}
function upgradeDateFields(root){
 (root||document).querySelectorAll('input[type="date"]').forEach(input=>{
  const iso=input.value;
  input.type='text';
  input.inputMode='numeric';
  input.autocomplete='off';
  input.placeholder='dd/mm/yyyy';
  input.value=ddmm(iso);
  input.addEventListener('input',()=>input.setCustomValidity(''));
  input.addEventListener('blur',()=>{
   const raw=input.value.trim();
   if(!raw){input.setCustomValidity('');return;}
   const parsed=isoFromDdmm(raw);
   if(parsed){input.value=ddmm(parsed);input.setCustomValidity('');}
   else input.setCustomValidity('Use dd/mm/yyyy, for example 15/01/2027');
  });
 });
}
function dateFieldValue(id){
 const el=document.getElementById(id);
 if(!el) return '';
 const raw=String(el.value||'').trim();
 if(!raw) return '';
 return isoFromDdmm(raw)||'';
}
function dateTime(value){
 if(!value)return '—';
 const parsed=new Date(value);
 if(Number.isNaN(parsed.getTime()))return '—';
 return parsed.toLocaleString('en-GB',{day:'2-digit',month:'short',year:'numeric',hour:'2-digit',minute:'2-digit',hour12:false});
}
function statementDate(value){
 if(!value)return '—';
 const parsed=new Date(value);
 return Number.isNaN(parsed.getTime())?'—':parsed.toLocaleDateString('en-GB',{day:'2-digit',month:'short',year:'numeric'});
}
function statementCashDelta(entry){
 const amount=Math.abs(Number(entry.amount_minor||0));
 if(entry.type==='payment')return amount;
 if(entry.type==='payment_reversal'||entry.type==='payment_refund'||entry.type==='refund')return -amount;
 return 0;
}
async function statementPage(){
 moneyLoadingState('Statement','Money received and money sent back, newest first.');
 if(!(profile.role==='super_admin'||permissionCache.view_financial_records===true)){
  throw new Error('You do not have permission to view the committee Statement.');
 }
 const {data:directory,error:directoryError}=await supabase.rpc('admin_student_directory');
 if(directoryError)throw directoryError;
 const students=directory||[];
 const nameById=new Map(students.map(s=>[s.student_id,s.full_name||s.student_number||'Student']));
 const ledgerResults=await Promise.all(students.map(async s=>{
  const {data,error}=await supabase.rpc('get_student_money_ledger',{p_student_id:s.student_id});
  if(error)throw error;
  const result=Array.isArray(data)?data[0]:data;
  return (result?.ledger||[]).map(entry=>({...entry,student_id:s.student_id,student_name:nameById.get(s.student_id)||'Student'}));
 }));
 const typeOrder={payment:0,payment_reversal:1,payment_refund:2,refund:2,obligation:3,waiver:4,waiver_reinstatement:5};
 // This page is the record of money the portal actually holds: cash in from
 // students, cash back out. Charges, waivers and reinstatements move no money,
 // so they are not statement lines here; they stay visible on the student
 // profile and on the money page. Every row below therefore changes the balance.
 const MOVEMENT_TYPES=new Set(['payment','payment_reversal','payment_refund','refund']);
 const entries=ledgerResults.flat().filter(entry=>MOVEMENT_TYPES.has(String(entry.type||''))).sort((a,b)=>{
  const byDate=new Date(a.date||0).getTime()-new Date(b.date||0).getTime();
  if(byDate)return byDate;
  const byType=(typeOrder[a.type]??99)-(typeOrder[b.type]??99);
  if(byType)return byType;
  return String(a.entry_id||'').localeCompare(String(b.entry_id||''));
 });
 let balance=0,moneyIn=0,moneyOut=0;
 const rows=entries.map(entry=>{
  const delta=statementCashDelta(entry);
  if(delta>0)moneyIn+=delta;
  if(delta<0)moneyOut+=Math.abs(delta);
  balance+=delta;
  return {...entry,statement_balance_minor:balance};
 });
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">COMMITTEE FINANCIAL RECORD</span><h2>Statement</h2><p>Money received and money sent back, newest first.</p></div><span class="student-tag">${rows.length} entries</span></div>
 <div class="metrics-grid statement-metrics">
  ${metric('Money in',money(moneyIn),'Student payments','green')}
  ${metric('Money out',money(moneyOut),'Reversals and refunds','')}
  ${metric('Balance of student money held by the committee',money(balance),'Money held for students, not the prom’s own balance.','blue')}
 </div>
 <div class="panel"><div class="panel-head"><div><h3>Money movement</h3><p>Payments received and refunds sent out, newest first. Every row here changes the balance; charges and waivers are on each student's profile instead.</p></div></div>
  ${rows.length?`<div class="table-wrap"><table class="statement-table"><thead><tr><th>Date</th><th>Student</th><th>Type</th><th>What happened</th><th>Amount</th><th>Balance</th></tr></thead><tbody>${[...rows].reverse().map(entry=>`<tr><td class="statement-date">${statementDate(entry.date)}</td><td>${esc(entry.student_name)}</td><td>${esc(statementTypeLabel(entry.type))}</td><td class="statement-description">${esc(statementEntryLabel(entry))}</td><td class="statement-money">${money(entry.amount_minor)}</td><td class="statement-money">${money(entry.statement_balance_minor)}</td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">Nothing recorded yet.</div>'}
 </div>`;
}

function permissionSummaryRow(p,roleMap,overrides,accountMap){
 const descriptions={reverse_payments:'Reverse a confirmed payment.',delete_deposit_rounds:'Delete a deposit round and return its allocations to student credit.',refund_student_credit:'Refund an exact amount from available student credit.',edit_extra_charge_amount:'Change the amount of an individual extra charge.',remove_student_obligations:'Remove an extra charge or another obligation.',waive_late_fees:'Waive all or part of a late fee.',edit_payment_schedule:'Edit deposit round details, including amount where allocation rules permit.',delete_students:'Permanently delete a student account and its attached records.',delete_committee_accounts:'Delete a committee login while retaining financial and audit history.',record_payments:'Record a confirmed payment.',approve_proofs:'Approve a submitted payment proof.',reject_proofs:'Reject a submitted payment proof.',view_students:'View the student directory and profiles.',view_financial_records:'View student financial records.',view_proofs:'View private payment proof files.',view_reports:'View financial reports.'};
 const enabled=roleMap[p.permission_key]===true;
 const rows=overrides.filter(o=>o.permission_key===p.permission_key);
 const overrideText=rows.length?rows.map(o=>esc(accountMap[o.user_id]?.full_name||o.user_id)+': <b>'+(o.is_enabled?'Allowed':'Denied')+'</b>').join('<br>'):'<span class="muted-text">No override — uses default</span>';
 const defaultControl='<span class="tag '+(enabled?'success':'muted')+'">'+(enabled?'Allowed':'Not allowed')+'</span><label class="switch"><input type="checkbox" data-perm="'+esc(p.permission_key)+'" '+(enabled?'checked':'')+'><span></span></label>';
 return '<div class="permission-capability-row"><div><b>'+esc(titleCase(p.permission_key))+'</b><small>'+esc(descriptions[p.permission_key]||p.description||'')+'</small></div><div class="permission-default-cell">'+defaultControl+'</div><div class="permission-override-cell">'+overrideText+'</div></div>';
}

async function settingsPage(){
 if(impersonation){toast('Committee settings are unavailable while viewing as a student.','error');navigateRoute('overview');return;}
 const [perms,role,accounts,userOverrides,maintenance]=await Promise.all([
  supabase.from('permission_catalog').select('*').order('permission_key'),
  supabase.from('role_permissions').select('*').eq('role','committee_member'),
  supabase.from('profiles').select('id,full_name,email,role,is_active').eq('role','committee_member').order('full_name'),
  supabase.from('user_permission_overrides').select('*').order('updated_at',{ascending:false}),
   supabase.from('settings').select('setting_value,updated_at,updated_by').eq('setting_key','student_portal_maintenance').maybeSingle()
 ]);
 for(const x of [perms,role,accounts,userOverrides,maintenance])if(x.error)throw x.error;
 const roleMap=Object.fromEntries((role.data||[]).map(x=>[x.permission_key,x.is_enabled]));
 const accountMap=Object.fromEntries((accounts.data||[]).map(x=>[x.id,x]));
  const maintenanceOn=maintenance.data?.setting_value===true;
  const maintenanceControl=`<div class="panel maintenance-control"><div class="panel-head"><div><h3>Student portal maintenance</h3><p>Hide the student workspace while keeping committee and admin access available.</p></div><span class="tag ${maintenanceOn?'danger':'success'}">${maintenanceOn?'Maintenance ON':'Portal online'}</span></div><div class="permission-row"><div><b>Student access</b><small>${maintenanceOn?'Students see the maintenance screen.':'Students can access their portal.'} Last changed: ${maintenance.data?.updated_at?dateTime(maintenance.data.updated_at):'Not yet changed'}</small></div><label class="switch"><input type="checkbox" id="student-maintenance-toggle" ${maintenanceOn?'checked':''}><span></span></label></div><p class="muted-text">This only switches the student page on or off. It does not stop a student who is already signed in from reading their own record.</p></div>`;
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">SUPER ADMIN CONTROL</span><h2>Committee permissions</h2><p>Change what committee accounts can do. Changes take effect at the account’s next sign-in or page reload.</p></div><div class="detail-actions"><button class="small-button" type="button" id="reset-permission-defaults">Reset to default</button><span class="student-tag">Super Admin only</span></div></div><div class="notice">Default permissions apply to all committee accounts. Individual overrides take priority over these defaults. Every change applies at once and is written to the audit log.</div>${maintenanceControl}<div class="panel"><div class="panel-head"><div><h3>Default committee permissions</h3><p>Toggle a capability on or off for the committee role.</p></div></div><div class="permission-capability-list"><div class="permission-capability-row permission-capability-header"><b>Capability</b><b>Committee default</b><b>Individual override</b></div>${(perms.data||[]).map(p=>permissionSummaryRow(p,roleMap,userOverrides.data||[],accountMap)).join('')}</div><p class="muted-text">An individual override replaces the committee default for that account only. Clearing it restores the current committee default.</p></div><div class="panel"><div class="panel-head"><div><h3>Individual account override</h3><p>Give or remove one committee member’s access to a specific action.</p></div></div>${accounts.data?.length?`<form id="override-form" class="override-form"><div><label>Committee account</label><select id="override-user" class="select" required>${accounts.data.map(u=>`<option value="${u.id}">${esc([u.full_name,u.email||''].filter(Boolean).join(' · '))}</option>`).join('')}</select></div><div><label>Permission</label><select id="override-permission" class="select" required>${(perms.data||[]).filter(p=>p.permission_key!=='refund_student_credit').map(p=>`<option value="${esc(p.permission_key)}">${esc(titleCase(p.permission_key))}</option>`).join('')}</select></div><div><label>Set access</label><select id="override-enabled" class="select"><option value="true">Allow</option><option value="false">Deny</option></select></div><button class="primary" type="submit">Save individual override</button></form>`:'<div class="empty-inline">No committee accounts created yet.</div>'}</div><div class="panel"><div class="panel-head"><div><h3>Active individual overrides</h3><p>Overrides take precedence over the committee defaults.</p></div></div>${userOverrides.data?.length?`<div class="table-wrap"><table><thead><tr><th>Account</th><th>Permission</th><th>Access</th><th>Reason</th><th></th></tr></thead><tbody>${userOverrides.data.map(o=>`<tr><td>${esc(accountMap[o.user_id]?.full_name||o.user_id)}</td><td>${esc(titleCase(o.permission_key))}</td><td><span class="tag ${o.is_enabled?'success':'danger'}">${o.is_enabled?'Allowed':'Denied'}</span></td><td>${esc(o.reason)}</td><td><button class="small-button" data-clear-override="${o.user_id}|${esc(o.permission_key)}">Clear override</button></td></tr>`).join('')}</tbody></table></div>`:'<div class="empty-inline">No individual overrides are set.</div>'}</div>`;
 
  const toggle=$('#student-maintenance-toggle');
  if(toggle)toggle.onchange=async()=>{
    toggle.disabled=true;
    const {data,error}=await supabase.rpc('set_student_portal_maintenance',{p_enabled:toggle.checked});
    if(error){toggle.checked=!toggle.checked;toast(error.message,'error');}
    else{toast(`Student portal maintenance ${data.enabled?'enabled':'disabled'}.`);await settingsPage();}
    toggle.disabled=false;
  };
  $('.content').querySelectorAll('[data-perm]').forEach(input=>input.onchange=async()=>{
  const next=input.checked,previous=!next,label=titleCase(input.dataset.perm);
  // A toggle applies straight away: no reason prompt. The change is still
  // written to the audit log, with a fixed note saying where it came from.
  input.disabled=true;
  const {error}=await supabase.rpc('set_committee_role_permission',{p_permission_key:input.dataset.perm,p_enabled:next,p_reason:'Changed from the committee permissions panel'});
  if(error){input.checked=previous;toast(error.message,'error');}
  else{
   const row=input.closest('.permission-capability-row');
   const tag=row&&row.querySelector('.permission-default-cell .tag');
   if(tag){tag.textContent=next?'Allowed':'Not allowed';tag.className='tag '+(next?'success':'muted');}
   toast(`${label} ${next?'enabled':'disabled'} for committee.`);
  }
  input.disabled=false;
 });
 $('#reset-permission-defaults')?.addEventListener('click',async()=>{
  const ok=await showPortalDialog({title:'Reset every committee permission to its default?',description:'Every default committee capability goes back to the snapshot taken when the portal was set up. Individual account overrides are not touched. The reset is written to the audit log.',fields:[],submitLabel:'Reset to default',danger:true});
  if(ok===null)return;
  const {data,error}=await supabase.rpc('reset_committee_permissions_to_defaults');
  if(error){toast(error.message,'error');return;}
  const changed=Number(data?.changed||0);
  toast(changed?`Committee permissions reset. ${changed} changed.`:'Committee permissions already match the default.');
  await settingsPage();
 });
 $('#override-form')?.addEventListener('submit',async e=>{e.preventDefault();const b=e.submitter;b.disabled=true;const args={p_user_id:$('#override-user').value,p_permission_key:$('#override-permission').value,p_enabled:$('#override-enabled').value==='true',p_reason:'Individual override set from the committee permissions panel'};const {error}=await supabase.rpc('set_committee_user_permission',args);if(error){toast(error.message,'error');b.disabled=false;return;}toast('Individual permission override saved.');await settingsPage();});
 $('.content').querySelectorAll('[data-clear-override]').forEach(b=>b.onclick=async()=>{const [userId,permissionKey]=b.dataset.clearOverride.split('|');b.disabled=true;const {error}=await supabase.rpc('clear_committee_user_permission_override',{p_user_id:userId,p_permission_key:permissionKey,p_reason:'Individual override cleared from the committee permissions panel'});if(error){toast(error.message,'error');b.disabled=false;return;}toast('Individual override cleared.');await settingsPage();});
}
async function passwordResetRequestsPage(){
 const {data,error}=await supabase.from('student_password_reset_requests')
  .select('id,typed_email,requested_at,status,outcome,sent_at,redeemed_at,resolved_student_id,source')
  .order('requested_at',{ascending:false}).limit(200);
 if(error)throw error;
 const {data:directory,error:directoryError}=await supabase.rpc('admin_student_directory');
 if(directoryError)throw directoryError;
 const studentById=new Map((directory||[]).map(row=>[row.student_id,row]));
 const who=r=>{
  const st=r.resolved_student_id?studentById.get(r.resolved_student_id):null;
  if(st)return `${esc(st.full_name||'Student')} · Student ${esc(st.student_number||'—')}`;
  if(r.resolved_student_id)return 'Account no longer exists';
  return 'No account matches this email';
 };
 const what=r=>{
  const s=String(r.outcome||r.status||'');
  if(s==='redeemed')return 'Link used, password changed';
  if(s==='sent')return 'Link sent';
  if(s==='failed')return 'Could not send';
  if(s==='no_match')return 'No account, nothing sent';
  if(s==='approved')return 'Approved by the committee';
  if(s==='pending')return 'Waiting for the committee';
  return '—';
 };
 const rows=(data||[]).map(r=>`<tr><td><b>${esc(r.typed_email||'—')}</b></td><td>${who(r)}</td><td>${dateTime(r.requested_at)}</td><td>${what(r)}</td><td>${r.sent_at?dateTime(r.sent_at):'—'}</td><td>${r.redeemed_at?dateTime(r.redeemed_at):'—'}</td></tr>`).join('');
 $('.content').innerHTML=`<div class='welcome-row'><div><span class='eyebrow'>ACCOUNT ACCESS</span><h2>Password resets</h2><p>A student asks from the sign-in screen and the link goes to the email on their account. This page is the record of what was asked and what was sent. Nothing here needs a decision.</p></div></div><div class='panel'><div class='panel-head'><div><h3>Requests</h3><p>Newest first. "No account matches this email" rows are attempts for an address that is not on any account; nothing was sent for those.</p></div></div><div class='table-wrap'><table><thead><tr><th>Email as typed</th><th>Student</th><th>Asked</th><th>What happened</th><th>Link sent</th><th>Password changed</th></tr></thead><tbody>${rows||"<tr><td colspan='6' class='empty-inline'>No reset requests yet.</td></tr>"}</tbody></table></div></div>`;
}

const ACTION_LABELS={student_dossier_viewed:'Opened a student profile',student_impersonation:'Viewed the portal as a student',student_impersonation_ended:'Stopped viewing as a student',payment_recorded:'Recorded a payment',payment_reversed:'Reversed a payment',payment_refunded:'Refunded credit',obligation_removed:'Removed a charge',late_fee_waived:'Waived a late fee',waiver_reinstated:'Reinstated a waived amount',temporary_password_issued:'Issued a temporary password',temporary_password_changed:'Changed their password',account_created:'Created an account',account_deleted:'Deleted an account',student_sessions_revoked:'Signed an account out everywhere',round_created:'Created a deposit round',round_deleted:'Deleted a deposit round',round_audience_changed:'Changed who a round is for',student_deadline_changed:'Changed a deadline',proof_approved:'Approved a payment receipt',proof_rejected:'Rejected a payment receipt'};
function actionLabel(key){const k=String(key||'');if(ACTION_LABELS[k])return ACTION_LABELS[k];const words=k.replace(/_/g,' ').trim();return words?words.charAt(0).toUpperCase()+words.slice(1):'—';}
async function mailPage(){
 const {data,error}=await supabase.rpc('admin_mail_dashboard');
 if(error)throw error;
 const people=data||[];
 const isSetUp=p=>!!p.last_sign_in_at&&p.must_change_password!==true;
 const notSetUp=people.filter(p=>!isSetUp(p)).length;
 const roleLabel=r=>r==='super_admin'?'Super Admin':r==='committee_member'?'Committee member':'Student';
 const stamp=v=>v?dateTime(v):'—';
 const rows=people.map(p=>{
  const sent=p.invite_sent_at?`${stamp(p.invite_sent_at)}${Number(p.invite_send_count)>1?` · ${p.invite_send_count} sends`:''}`:'Not sent';
  const done=isSetUp(p);
  return `<tr data-setup="${done?'yes':'no'}" data-search="${esc([p.full_name,p.email,p.role].join(' ').toLowerCase())}"><td data-label="Person"><b>${esc(p.full_name||'—')}</b><small>${esc(roleLabel(p.role))}${p.student_number?' · '+esc(p.student_number):''}${p.is_active===false?' · Inactive':''}</small></td><td data-label="Email">${esc(p.email||'—')}</td><td data-label="Invite sent">${esc(sent)}</td><td data-label="Set up"><span class="tag ${done?'success':'pending'}">${done?'Set up':'Not set up'}</span></td><td data-label="Last sign-in">${esc(done?stamp(p.last_sign_in_at):'—')}</td><td data-label="Reset sent">${esc(p.reset_sent_at?`${stamp(p.reset_sent_at)}${Number(p.reset_send_count)>1?` · ${p.reset_send_count} sends`:''}`:'Not sent')}</td><td data-label="Send" class="row-actions"><button class="small-button" data-send-mail="${p.profile_id}" data-role="${esc(p.role)}" data-name="${esc(p.full_name||p.email||'this account')}">Invite</button> <button class="small-button" data-send-reset="${p.profile_id}" data-role="${esc(p.role)}" data-email="${esc(p.email||'')}" data-name="${esc(p.full_name||p.email||'this account')}" data-active="${p.is_active===false?'no':'yes'}" data-setup="${done?'yes':'no'}" data-reset-at="${esc(p.reset_sent_at||'')}">Reset mail</button></td></tr>`;
 }).join('');
 $('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">ACCESS</span><h2>Mail</h2><p>Every account, who has been sent their invite, and who has not set up yet.</p></div><div class="detail-actions"><span class="student-tag">${people.length===1?'1 account':people.length+' accounts'}</span></div></div><div class="panel"><div class="toolbar student-directory-toolbar"><div class="student-standing-filter" role="group" aria-label="Filter by setup"><button type="button" class="filter-chip active" data-setup-filter="All">All</button><button type="button" class="filter-chip" data-setup-filter="no">Not set up (${notSetUp})</button></div><span class="muted-text" id="mail-count">${people.length===1?'1 account':people.length+' accounts'}</span></div><div id="mail-notice"></div><div class="table-wrap"><table><thead><tr><th>Person</th><th>Email</th><th>Invite sent</th><th>Set up</th><th>Last sign-in</th><th>Reset sent</th><th></th></tr></thead><tbody id="mail-rows">${rows}</tbody></table></div></div>`;
 const apply=()=>{const f=document.querySelector('[data-setup-filter].active')?.dataset.setupFilter||'All';let shown=0;document.querySelectorAll('#mail-rows tr').forEach(r=>{const ok=f==='All'||r.dataset.setup==='no';r.hidden=!ok;if(ok)shown++;});$('#mail-count').textContent=`${shown} of ${people.length} ${people.length===1?'account':'accounts'}`;};
 document.querySelectorAll('[data-setup-filter]').forEach(b=>b.onclick=()=>{document.querySelectorAll('[data-setup-filter]').forEach(x=>x.classList.toggle('active',x===b));apply();});
 apply();
 document.querySelectorAll('[data-send-mail]').forEach(b=>b.onclick=async()=>{
  const id=b.dataset.sendMail,role=b.dataset.role,name=b.dataset.name;
  const original=b.textContent;b.disabled=true;b.textContent='Sending…';
  let message='';
  try{
   const res=role==='student'
    ?await supabase.functions.invoke('student-welcome-email',{body:{user_id:id}})
    :await supabase.functions.invoke('admin-account-link',{body:{user_id:id,send:true}});
   const problem=res.error||res.data?.error;
   if(problem)message=`Could not send to ${name}: ${problem.message||problem}`;
   else if(role==='student')message=`Welcome email sent to ${res.data?.sent_to||name}.`;
   else if(res.data?.emailed)message=`Setup email sent to ${res.data?.email||name}.`;
   else message=`The setup email did not send${res.data?.error?': '+res.data.error:''}. Nothing was marked as sent.`;
  }catch(e){message=`Could not send to ${name}: ${e?.message||e}`;}
  await mailPage();
  const host=$('#mail-notice');if(host)host.innerHTML=`<div class="notice">${esc(message)}</div>`;
 });
 document.querySelectorAll('[data-send-reset]').forEach(b=>b.onclick=async()=>{
  const id=b.dataset.sendReset,role=b.dataset.role,email=b.dataset.email,name=b.dataset.name;
  const active=b.dataset.active!=='no',beforeReset=b.dataset.resetAt||'';
  b.disabled=true;b.textContent='Sending…';
  let message='';
  // The reset mail only reaches an active account. Refuse out loud rather than
  // showing a success message for a send that cannot happen.
  if(role==='student'&&!active){
   message=`${name} is deactivated, so no reset mail can be sent. Reactivate the account first, then send the reset mail.`;
  }else try{
   const res=role==='student'
    ?await supabase.functions.invoke('student-password-reset',{body:{email}})
    :await supabase.functions.invoke('admin-account-link',{body:{user_id:id,send:true,reset:true}});
   const problem=res.error||res.data?.error;
   if(problem)message=`Could not send a reset mail to ${name}: ${problem.message||problem}`;
   else if(role!=='student')message=res.data?.emailed?`Committee reset mail sent to ${res.data?.email||email}.`:`The reset mail did not send${res.data?.error?': '+res.data.error:''}.`;
   else{
    // The student function answers the same way whether or not it sent, so the
    // dashboard is the only honest witness: the row stamps only when a mail went.
    const {data:fresh}=await supabase.rpc('admin_mail_dashboard');
    const row=(fresh||[]).find(x=>x.profile_id===id);
    const stamped=!!row?.reset_sent_at&&row.reset_sent_at!==beforeReset;
    message=stamped?`Reset mail sent to ${email}.`:`No reset mail went to ${email}. Nothing was recorded as sent.`;
   }
  }catch(e){message=`Could not send a reset mail to ${name}: ${e?.message||e}`;}
  await mailPage();
  const host=$('#mail-notice');if(host)host.innerHTML=`<div class="notice">${esc(message)}</div>`;
 });
}

async function auditPage(){const {data,error}=await supabase.from('audit_logs').select('id,action_key,entity_type,entity_id,reason,created_at,actor_user_id,actor_name,impersonated_student_id,before_data,after_data,metadata').order('created_at',{ascending:false}).limit(100);if(error)throw error;const [students,profiles]=await Promise.all([supabase.from('students').select('id,student_number,profile_id'),supabase.from('profiles').select('id,full_name,email')]);if(students.error)throw students.error;if(profiles.error)throw profiles.error;const profileById=Object.fromEntries((profiles.data||[]).map(p=>[p.id,p]));const studentById=Object.fromEntries((students.data||[]).map(st=>[st.id,{...st,...profileById[st.profile_id]}]));const entityLabel=x=>{const id=x.entity_id||'';if(x.entity_type==='student'){const st=studentById[id];return st?`${st.full_name||'Student'}${st.student_number?' · Student '+st.student_number:''}`:`Deleted student${(x.after_data?.full_name||x.before_data?.full_name)?' · '+(x.after_data?.full_name||x.before_data?.full_name):''}`;}if(x.entity_type==='profile'){const p=profileById[id];return p?.full_name||x.after_data?.full_name||x.before_data?.full_name||'Deleted account';}if(x.entity_type==='committee_account'){return x.before_data?.full_name||x.metadata?.full_name||'Deleted committee account';}return id&&/^[0-9a-f]{8}-[0-9a-f-]{27}$/i.test(id)?`${titleCase(x.entity_type)} record`:id||'—';};$('.content').innerHTML=`<div class="welcome-row"><div><span class="eyebrow">SECURITY & ACCOUNTABILITY</span><h2>Activity log</h2><p>What the committee has done recently, newest first.</p></div></div><div class="panel"><div class="table-wrap"><table><thead><tr><th>When</th><th>Who</th><th>What</th><th>About</th><th>Why</th><th>Viewed as</th></tr></thead><tbody>${(data||[]).map(x=>`<tr><td>${dateTime(x.created_at)}</td><td>${esc(x.actor_name||'Former account / system')}</td><td><b>${esc(actionLabel(x.action_key))}</b></td><td>${esc(entityLabel(x))}</td><td>${esc(x.reason||'—')}</td><td>${x.impersonated_student_id?'Student session':'—'}${x.action_key==='student_permanently_deleted'&&x.metadata?.external_cleanup?.status==='pending'?`<div><small>External cleanup pending</small><button class="small-button" data-retry-deletion="${x.id}">Retry cleanup</button></div>`:''}</td></tr>`).join('')}</tbody></table></div></div>`;
 $('.content').querySelectorAll('[data-retry-deletion]').forEach(b=>b.addEventListener('click',async()=>{b.disabled=true;const {data,error}=await supabase.functions.invoke('admin-delete-student',{body:{audit_id:Number(b.dataset.retryDeletion)}});if(error||data?.status==='pending'){let msg=data?.error||error?.message||'External cleanup remains pending.';try{const res=error?.context;const body=res&&typeof res.clone==='function'?await res.clone().json():res&&typeof res.json==='function'?await res.json():null;if(body){msg=[body.error||msg,body.detail].filter(Boolean).join(' — ');}}catch{}toast(msg,'error');b.disabled=false;return;}toast('External cleanup completed.');await auditPage();}));}

if(SUPABASE_PUBLISHABLE_KEY==='REPLACE_WITH_SUPABASE_PUBLISHABLE_KEY'){
 app.innerHTML='<div class="config-error"><h2>Portal configuration required</h2><p>Add your Supabase publishable key in <code>src/config.js</code> before running the portal.</p></div>';
}else{
 new MutationObserver(()=>upgradeDateFields(document)).observe(document.body,{childList:true,subtree:true});
 pendingRecoveryTokenHash=readRecoveryTokenHash();
 supabase=createClient(SUPABASE_URL,SUPABASE_PUBLISHABLE_KEY,{auth:{persistSession:true,autoRefreshToken:true,detectSessionInUrl:true}});
 // Edge Functions answer a refusal with a JSON body such as {error, detail}, and the
 // client only surfaces "Edge Function returned a non-2xx status code". Read the body
 // once and put the real reason on the error, so every screen shows why it was refused.
 const invokeRaw=supabase.functions.invoke.bind(supabase.functions);
 supabase.functions.invoke=async(...invokeArgs)=>{
  const result=await invokeRaw(...invokeArgs);
  if(result&&result.error){
   try{
    const ctx=result.error.context;
    const body=ctx&&typeof ctx.clone==='function'?await ctx.clone().json():ctx&&typeof ctx.json==='function'?await ctx.json():null;
    if(body&&typeof body==='object'){
     const reason=[body.error||body.message,body.detail].filter(x=>typeof x==='string'&&x.trim()).join(' — ');
     if(reason)result.error=Object.assign(new Error(reason),{context:ctx,name:result.error.name||'EdgeFunctionError'});
    }
   }catch{}
  }
  return result;
 };
 supabase.auth.onAuthStateChange((_event,s)=>{session=s;if(!s){profile=null;student=null;impersonation=null;if(pendingRecoveryTokenHash)return;loginScreen();}});
 loadUser();
}
