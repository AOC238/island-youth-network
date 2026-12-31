// Anonymous visit counter: which sections people open and how long they stay.
// No cookies, nothing saved on the device, no names or accounts. See visits-setup.sql.
(()=>{
const C=window.IYN_CONFIG||{},HOSTS=["islandyouthnetwork.org","www.islandyouthnetwork.org"];
if(!C.url||!C.anonKey||!HOSTS.includes(location.hostname)||navigator.webdriver)return;
if(navigator.globalPrivacyControl||navigator.doNotTrack==="1"||!window.crypto||!crypto.randomUUID)return;
const KNOWN=["home","learn","talk","opportunities","community","events","delegations","news","play","search","profile","join","signin"];
const section=()=>{const s=location.hash.slice(1).split("-")[0]||"home";return KNOWN.includes(s)?s:"other"};
let source="direct";
try{const h=new URL(document.referrer).hostname.toLowerCase().replace(/^www\./,"");if(h&&!HOSTS.includes(h)&&/^[a-z0-9.-]{1,80}$/.test(h))source=h}catch{}
const visit=crypto.randomUUID(),device=matchMedia("(pointer:coarse)").matches?"phone":"computer";
let step=0,now="",ms=0,since=0,sent=-1;
const secs=()=>Math.min(3600,Math.round((ms+(since?performance.now()-since:0))/1000));
function send(){const s=secs();if(s===sent)return;sent=s;
 fetch(C.url+"/rest/v1/rpc/count_visit",{method:"POST",keepalive:true,headers:{"Content-Type":"application/json",apikey:C.anonKey},
  body:JSON.stringify({p_visit:visit,p_step:step,p_section:now,p_seconds:s,p_source:source,p_device:device})}).catch(()=>{})}
function open(){const s=section();if(s===now||step>=200)return;if(step)send();
 now=s;step++;ms=0;sent=-1;since=document.hidden?0:performance.now();send()}
addEventListener("hashchange",open);
document.addEventListener("visibilitychange",()=>{if(document.hidden){if(since){ms+=performance.now()-since;since=0}send()}else since=performance.now()});
addEventListener("pagehide",send);
open();
})();
