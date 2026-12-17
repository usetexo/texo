import Foundation

/// Bounded DOM protocol shared by browser panes. It never
/// serializes HTML, browser storage, password values, or hidden form fields.
public enum BrowserDocument {
    public static let script = #"""
(o) => {
  const fail=(code,message)=>({ok:false,error:{code,message}});
  if(Date.now()>=o.expires_ms) return fail('expired','Request expired before execution; observe before retrying');
  const publicURL=()=>{const u=new URL(location.href);u.username='';u.password='';return u.href;};
  const sensitive='input[type=password],input[type=file],input[type=hidden],[autocomplete=current-password],[autocomplete=new-password]';
  const key='__ctxDocumentAutomationV1';
  let s=window[key];
  if(!s) {
    s={id:Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-'),revision:0,refs:new Map(),snapshots:new Map(),counter:0};
    s.observer=new MutationObserver(records=>{if(records.length)s.revision++});
    s.observer.observe(document,{subtree:true,childList:true,attributes:true,characterData:true});
    Object.defineProperty(window,key,{value:s});
  }
  if(s.observer.takeRecords().length)s.revision++;
  const visible=el=>{
    if(!el || !el.isConnected || !el.getClientRects().length)return false;
    for(let a=el;a;a=a.parentElement){const c=getComputedStyle(a);if(c.display==='none'||c.visibility==='hidden'||c.visibility==='collapse'||Number(c.opacity)===0)return false;}
    return true;
  };
  const old=o.snapshot&&s.snapshots.get(o.snapshot);
  const validDocument=old&&old.url===location.href;
  const valid=validDocument&&old.revision===s.revision;
  if(o.action==='wait') {
    if(!validDocument)return fail('stale_document','Document or URL changed; observe again');
    try{return {ok:true,ready:visible(document.querySelector(o.selector)),document_id:s.id,url:publicURL()};}
    catch{return fail('invalid_selector','Invalid CSS selector');}
  }
  if(o.action==='act'||o.action==='navigate') {
    if(!valid)return fail('stale_snapshot','Page changed; observe again before acting');
    if(o.action==='navigate') {
      let url;try{url=new URL(o.url);}catch{return fail('invalid_url','Invalid URL');}
      if(!['https:','http:'].includes(url.protocol)||url.username||url.password)return fail('invalid_url','HTTP(S) URL without credentials required');
      s.revision++;s.refs.clear();
      location.assign(url.href);
      return {ok:true,dispatched:true,needs_observation:true};
    }
    const entry=s.refs.get(o.ref), el=entry&&entry.element.deref();
    if(!entry||entry.snapshot!==o.snapshot||!visible(el))return fail('stale_ref','Element reference expired; observe again');
    if(el.disabled||el.closest('[inert]')||el.getAttribute('aria-disabled')==='true')return fail('disabled','Element is disabled');
    if(el.matches(sensitive))return fail('unsupported_element','Sensitive or hidden input is not supported');
    if(Date.now()>=o.expires_ms)return fail('expired','Request expired before action');
    // Consume before dispatch so a partially failed action cannot reuse its reference.
    s.revision++;s.refs.clear();
    try {
      if(o.kind==='click')el.click();
      else if(o.kind==='input') {
        if(typeof o.text!=='string'||o.text.length>16000)return fail('invalid_input','Input requires bounded text');
        if(el.readOnly)return fail('readonly','Element is read only');
        if(el instanceof HTMLInputElement&&['button','submit','reset','checkbox','radio','image'].includes(el.type))return fail('unsupported_element','Use click for this input type');
        if(el instanceof HTMLInputElement||el instanceof HTMLTextAreaElement) {
          const proto=el instanceof HTMLInputElement?HTMLInputElement.prototype:HTMLTextAreaElement.prototype;
          Object.getOwnPropertyDescriptor(proto,'value').set.call(el,o.text);
        } else if(el.isContentEditable)el.textContent=o.text;
        else return fail('unsupported_element','Expected input, textarea or contenteditable');
        el.dispatchEvent(new Event('input',{bubbles:true}));el.dispatchEvent(new Event('change',{bubbles:true}));
      } else if(o.kind==='select') {
        if(!(el instanceof HTMLSelectElement)||![...el.options].some(x=>x.value===o.text&&!x.disabled))return fail('invalid_option','Select requires an enabled option value');
        el.value=o.text;el.dispatchEvent(new Event('input',{bubbles:true}));el.dispatchEvent(new Event('change',{bubbles:true}));
      } else if(o.kind==='scroll') {
        if(!Number.isFinite(o.x)||!Number.isFinite(o.y)||Math.abs(o.x)>100000||Math.abs(o.y)>100000)return fail('invalid_scroll','Invalid scroll delta');
        (el===document.body?document.scrollingElement:el).scrollBy({left:o.x,top:o.y,behavior:'instant'});
      } else return fail('unsupported_action','Unknown action');
      return {ok:true,dispatched:true,needs_observation:true,url:publicURL(),document_id:s.id};
    } catch {return fail('action_failed','Action failed or partially executed; observe before retrying');}
  }
  if(o.action!=='observe')return fail('unsupported_action','Unknown document action');
  if(o.snapshot&&!validDocument)return fail('stale_document','Document or URL changed while waiting; observe again');
  const r=o.read||{}, offset=r.offset??0, limit=r.limit??40, max=r.max_chars??12000;
  if(!Number.isInteger(offset)||offset<0||offset>100000||!Number.isInteger(limit)||limit<1||limit>200||!Number.isInteger(max)||max<256||max>32000)return fail('invalid_bounds','Invalid read bounds');
  let root=document.body||document.documentElement;
  if(r.selector) {
    try{const matches=document.querySelectorAll(r.selector);if(matches.length!==1)return fail('selector_matches','Selector must match exactly one root');root=matches[0];}
    catch{return fail('invalid_selector','Invalid CSS selector');}
  }
  const textBudget=Math.floor(max/2);
  let remaining=max-textBudget, truncated=false, scanLimited=false;
  const bounded=value=>{const t=String(value||'').replace(/\s+/g,' ').trim();const result=t.slice(0,Math.min(remaining,1000));remaining-=result.length;if(result.length<t.length)truncated=true;return result;};
  const snapshot=s.id+':'+s.revision+':'+(++s.counter);
  s.snapshots.set(snapshot,{url:location.href,revision:s.revision});
  while(s.snapshots.size>16)s.snapshots.delete(s.snapshots.keys().next().value);
  s.refs.clear();
  const ref=el=>{const id=snapshot+':e'+(s.refs.size+1);s.refs.set(id,{snapshot,element:new WeakRef(el)});return id;};
  // Text is walked in bounded chunks instead of materializing body.innerText/HTML.
  const textOf=(node,cap,skip=0)=>{
    const walker=document.createTreeWalker(node,NodeFilter.SHOW_TEXT);
    let out='',seen=0,visited=0,n,more=false;
    while((n=walker.nextNode())) {
      if(++visited>20000){scanLimited=true;more=true;break;}
      const el=n.parentElement;
      if(!el||el.closest('script,style,noscript,template,input,textarea,select')||!visible(el))continue;
      const raw=n.nodeValue.replace(/\s+/g,' ').trim();if(!raw)continue;
      const value=raw+' ';
      if(seen+value.length<=skip){seen+=value.length;continue;}
      const fragment=value.slice(Math.max(0,skip-seen));seen+=value.length;
      const available=cap-out.length;out+=fragment.slice(0,available);
      if(fragment.length>available){more=true;break;}
    }
    return {value:out.trim(),more};
  };
  const selectorOf=el=>{
    if(el.id&&document.querySelectorAll('#'+CSS.escape(el.id)).length===1)return '#'+CSS.escape(el.id);
    const parts=[];for(let n=el;n&&n!==document.documentElement;n=n.parentElement){const tag=n.tagName.toLowerCase();let index=1;for(let p=n.previousElementSibling;p;p=p.previousElementSibling)if(p.tagName===n.tagName)index++;parts.unshift(tag+':nth-of-type('+index+')');if(parts.length===10)break;}return parts.join(' > ');
  };
  const tables=[];
  const candidates=root.matches('table,[role=table],[role=grid]')?[root]:root.querySelectorAll('table,[role=table],[role=grid]');
  for(const table of Array.from(candidates).slice(0,8)) {
    if(!visible(table))continue;
    const rows=table.querySelectorAll('tr,[role=row]'), result=[];
    for(let i=offset;i<Math.min(rows.length,offset+limit)&&remaining>0;i++) {
      if(!visible(rows[i]))continue;
      const cells=[];
      for(const c of Array.from(rows[i].querySelectorAll('th,td,[role=cell],[role=columnheader],[role=gridcell]')).slice(0,40)) {
        if(remaining<=0)break;
        const t=textOf(c,Math.min(remaining,1000));cells.push(t.value);remaining-=t.value.length;truncated ||=t.more;
      }
      result.push({index:i,ref:ref(rows[i]),selector:selectorOf(rows[i]),cells});
    }
    const next=result.length?result[result.length-1].index+1:offset;
    tables.push({index:tables.length,selector:selectorOf(table),total_rows:rows.length,offset,rows:result,next_offset:next,has_more:rows.length>next});
  }
  const elements=[];
  const interactive='a[href],button,input,textarea,select,summary,[onclick],[role=button],[role=link],[contenteditable=true],[tabindex]';
  const all=root.querySelectorAll(interactive);
  const actionable=[root,...Array.from(all).slice(0,20000)].filter(el=>visible(el)&&!el.matches(sensitive));
  if(all.length>20000)scanLimited=true;
  // Root always has a reference, enabling explicit document/container scrolling.
  const rootRef=ref(root);
  const eligible=actionable.filter(el=>el!==root||root.matches(interactive));
  for(const el of eligible.slice(offset,offset+limit)) {
    if(remaining<=0){truncated=true;break;}
    const label=el.getAttribute('aria-label')||el.getAttribute('title')||textOf(el,300).value||el.getAttribute('placeholder')||'';
    const item={ref:ref(el),selector:selectorOf(el),tag:el.tagName.toLowerCase(),type:el.getAttribute('type'),role:el.getAttribute('role'),name:bounded(label),disabled:!!el.disabled};
    if(el instanceof HTMLInputElement||el instanceof HTMLTextAreaElement||el instanceof HTMLSelectElement)item.value=bounded(el.value);
    if(el instanceof HTMLAnchorElement){try{const u=new URL(el.href);u.username='';u.password='';item.href=bounded(u.href);}catch{}}
    if(el instanceof HTMLSelectElement)item.options=Array.from(el.options).slice(0,40).map(x=>({value:bounded(x.value),label:bounded(x.text),disabled:x.disabled}));
    elements.push(item);
  }
  const children=[];
  for(const el of Array.from(root.children).slice(offset,offset+limit)) {
    if(!visible(el)||el.matches('script,style')||el.matches(sensitive))continue;
    children.push({ref:ref(el),selector:selectorOf(el),tag:el.tagName.toLowerCase(),role:el.getAttribute('role'),name:bounded(el.getAttribute('aria-label')||textOf(el,120).value)});
  }
  const text=textOf(root,textBudget,offset*textBudget);truncated ||=text.more;
  return {ok:true,url:publicURL(),title:document.title.slice(0,512),ready_state:document.readyState,document_id:s.id,snapshot,
    scroll:{x:root===document.body?scrollX:root.scrollLeft,y:root===document.body?scrollY:root.scrollTop,width:root.scrollWidth,height:root.scrollHeight},
    root_ref:rootRef,root_selector:selectorOf(root),text:text.value,text_segment:offset,text_segment_chars:textBudget,text_has_more:text.more,
    tables,children,children_has_more:root.children.length>offset+limit,elements,elements_total:eligible.length,elements_has_more:eligible.length>offset+limit,
    bounds:{offset,limit,max_chars:max},truncated,scan_limited:scanLimited,
    limits:'Rendered main-document DOM only; iframe/shadow/canvas and virtualized or server-paged rows require separate inspection. Table offsets count DOM rows including headers. Text segment uses offset*text_segment_chars.'};
}
"""#
}
