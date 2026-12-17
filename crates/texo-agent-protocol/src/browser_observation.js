// Read-only geometry for one capture. DOM geometry and sampled hit tests are
// observations, not proof of semantic completeness or absence of all occlusion.
(options = {}) => {
  const mode = options.scope || 'viewport';
  const rect = r => ({x:r.x, y:r.y, width:r.width, height:r.height});
  const intersect = (a,b) => {
    const x=Math.max(a.x,b.x), y=Math.max(a.y,b.y);
    return {x,y,width:Math.max(0,Math.min(a.x+a.width,b.x+b.width)-x),
      height:Math.max(0,Math.min(a.y+a.height,b.y+b.height)-y)};
  };
  const area = r => r.width*r.height;
  const pageRect = el => { const r=el.getBoundingClientRect();
    return {x:r.x+scrollX,y:r.y+scrollY,width:r.width,height:r.height}; };
  const root=document.documentElement, body=document.body, vv=visualViewport;
  const viewport={width:innerWidth,height:innerHeight,dpr:devicePixelRatio,
    scroll_x:scrollX,scroll_y:scrollY,
    visual:vv?{x:vv.pageLeft,y:vv.pageTop,width:vv.width,height:vv.height,scale:vv.scale}:null};
  const visible=vv?{x:vv.pageLeft,y:vv.pageTop,width:vv.width,height:vv.height}:
    {x:scrollX,y:scrollY,width:innerWidth,height:innerHeight};
  const documentRect={x:0,y:0,width:Math.max(innerWidth,root.scrollWidth,body?.scrollWidth||0),
    height:Math.max(innerHeight,root.scrollHeight,body?.scrollHeight||0)};
  let capture=mode==='page'?documentRect:visible;
  if(mode==='element') {
    if(!options.selector) throw Error('element screenshot requires selector');
    const matches=document.querySelectorAll(options.selector);
    if(matches.length!==1) throw Error('element selector must match exactly one element');
    capture=pageRect(matches[0]);
    if(!area(capture)) throw Error('screenshot target has no rendered area');
  }
  const describe = (el,selector) => {
    const bounds=pageRect(el); let available=intersect(bounds,capture);
    let hidden=false, ancestorClipped=false;
    for(let a=el;a;a=a.parentElement) {
      const style=getComputedStyle(a);
      hidden ||= style.display==='none'||style.visibility==='hidden'||Number(style.opacity)===0;
      if(a===el) continue;
      const r=pageRect(a), documentAncestor=a===root||a===body;
      // Document scrolling is captured by page extent, but overflow:hidden/clip
      // still clips descendants even in a whole-document image.
      const pattern=documentAncestor?/(hidden|clip)/:/(hidden|clip|auto|scroll)/;
      const clipX=pattern.test(style.overflowX),clipY=pattern.test(style.overflowY);
      const client={x:r.x+a.clientLeft,y:r.y+a.clientTop,width:a.clientWidth,height:a.clientHeight};
      const before=area(available);
      if(clipX) available=intersect(available,{x:client.x,y:available.y,width:client.width,height:available.height});
      if(clipY) available=intersect(available,{x:available.x,y:client.y,width:available.width,height:client.height});
      ancestorClipped ||= area(available)<before;
    }
    if(hidden) available={...available,width:0,height:0};
    const ratio=area(bounds)?area(available)/area(bounds):0;
    let occluded=0,sampled=0;
    const onScreen=intersect(available,visible);
    if(area(onScreen)) for(const [fx,fy] of [[.1,.1],[.9,.1],[.5,.5],[.1,.9],[.9,.9]]) {
      const x=onScreen.x+onScreen.width*fx-scrollX,y=onScreen.y+onScreen.height*fy-scrollY;
      const top=document.elementFromPoint(x,y);sampled++;
      if(top&&top!==el&&!el.contains(top)) occluded++;
    }
    let embedded=null;
    if(el.tagName==='IFRAME') {
      try {const w=el.contentWindow;embedded={width:w.innerWidth,height:w.innerHeight,
        scroll_x:w.scrollX,scroll_y:w.scrollY,document_width:w.document.documentElement.scrollWidth,
        document_height:w.document.documentElement.scrollHeight};}
      catch {embedded={access:'cross_origin_uninspected'};}
    }
    return {selector,tag:el.tagName.toLowerCase(),bounds,visible_rect:available,
      geometric_coverage:ratio>=.999?'complete':ratio>0?'partial':'missing',visible_ratio:ratio,
      ancestor_clipped:ancestorClipped,occlusion:occluded?'occluded_at_samples':sampled?'clear_at_samples':'not_sampled',
      scrollable:el.scrollHeight>el.clientHeight||el.scrollWidth>el.clientWidth,
      scroll:{x:el.scrollLeft,y:el.scrollTop,width:el.scrollWidth,height:el.scrollHeight},
      embedded,semantic_coverage:'unverified'};
  };
  const selectors=[...new Set([...(options.targets||[]),...(options.selector?[options.selector]:[])])];
  const targets=selectors.map(selector=>{
    const matches=document.querySelectorAll(selector);
    return matches.length===1?describe(matches[0],selector):
      {selector,matches:matches.length,geometric_coverage:matches.length?'ambiguous':'missing'};
  });
  const surfaces=[...document.querySelectorAll('canvas,iframe,dialog,[role="dialog"]')].slice(0,12)
    .map(el=>describe(el,null));
  return {scope:mode,state:options.state||null,url:location.href,viewport,document:documentRect,
    capture_rect:rect(capture),document_coverage:area(intersect(documentRect,capture))>=area(documentRect)?'complete':'partial',
    targets,surfaces,observed_at_ms:Date.now(),
    limits:'Geometry and sampled occlusion only. Scroll containers, embedded documents, virtualized content and canvas camera states may need separate observations.'};
}
