/// The compatibility boundary translates portable provider modules into the
/// existing CatVod contract. Provider code remains independently replaceable.
const guoModuleAdapter = r'''
globalThis.__createGuoHost=function(meta){
  const call=(op,args)=>{const r=sendMessage('videoHost',JSON.stringify(['guo',[op,args]]));if(r&&r.__error)throw Error(r.__error);return r;};
  const binary=new Set(['utf8Encode','hexDecode','base64Decode','sha256','sha512','md5','randomBytes','gzip','gunzip','aesCbcEncrypt','aesCbcDecrypt','aesGcmSeal','aesGcmOpen','ecdhP256','hkdfSha256']);
  const bytes=value=>typeof value==='string'?call('utf8Encode',[value]):Array.from(value||[]);
  const normalize=value=>value instanceof Uint8Array||value instanceof ArrayBuffer?Array.from(value instanceof ArrayBuffer?new Uint8Array(value):value):value;
  const utilities=['parseHtml','utf8Encode','utf8Decode','hexEncode','hexDecode','base64Encode','base64Decode','sha256','sha512','md5','randomBytes','gzip','gunzip','aesCbcEncrypt','aesCbcDecrypt','aesGcmSeal','aesGcmOpen','ecdhP256KeyPair','ecdhP256','hkdfSha256'];
  const host={source:meta.id};
  const publishers=new Set(meta.publisherOrigins||[]), verifiedPublishers=new Map(), discoveredOrigins=new Map();
  const publisherLifetime=30*60*1000;
  for(const op of utilities)host[op]=(...args)=>{const value=call(op,args.map(normalize));if(op==='ecdhP256KeyPair')return {privateKey:Uint8Array.from(value.privateKey),publicKey:Uint8Array.from(value.publicKey)};return binary.has(op)?Uint8Array.from(value):value;};
  const check=address=>{
    const url=new URL(address);if(!['http:','https:'].includes(url.protocol)||url.username||url.password)throw Error('模块网络地址无效');
    const allowed=discoveredOrigins.get(url.origin)>Date.now()||(meta.hosts||[]).some(h=>h.startsWith('*.')?url.hostname.endsWith(h.slice(1)):url.hostname===h);
    if(!allowed)throw Error('模块未声明网络域名：'+url.hostname);return url;
  };
  host.fetch=options=>{
    const target=check(options.url);
    const r=call('fetch',[options.url,{method:options.method||'GET',headers:options.headers||{},
      ...(options.body!=null?{body:normalize(options.body),binaryBody:typeof options.body!=='string'}:{}),buffer:options.binary?1:undefined,
      redirect:options.followRedirects===true,timeout:Math.min(options.timeoutMs||15000,25000),limit:options.limit}]);
    const headers={};
    for(const [name,value] of Object.entries(r.headers||{})){
      const lower=name.toLowerCase();
      const values=Array.isArray(value)?value.map(String):lower==='set-cookie'
        ?String(value).split(/,(?=\s*[^;,=\s]+=)/).map(line=>line.trim()):[String(value)];
      headers[lower]=values;
      headers[lower.replace(/(^|-)[a-z]/g,v=>v.toUpperCase())]=values;
    }
    const result={status:r.status,url:r.url||options.url,headers,body:options.binary?Uint8Array.from(normalize(r.content)):r.content};
    if(publishers.has(target.origin)&&target.pathname==='/'&&
       (r.status===200||[301,302,303,307,308].includes(r.status))){
      try {if(new URL(result.url).origin===target.origin)verifiedPublishers.set(target.origin,Date.now()+publisherLifetime);} catch(_) {}
    }
    if(!options.anyStatus&&!(options.acceptStatus||[]).includes(r.status)&&(r.status<200||r.status>=300))throw Object.assign(Error('源站返回 HTTP '+r.status),result);
    return result;
  };
  host.allowPublishedOrigin=(address,publisher)=>{
    const now=Date.now(), expires=verifiedPublishers.get(publisher);
    if(!(expires>now))return false;
    let url;
    try {url=new URL(address);} catch(_) {return false;}
    if(url.protocol!=='https:'||url.username||url.password||url.port||url.pathname!=='/'||url.search||url.hash||
       !/\.(?:[a-z]{2,}|xn--[a-z0-9-]+)$/.test(url.hostname)||url.hostname.endsWith('.local'))return false;
    for(const [origin,until] of discoveredOrigins)if(until<=now)discoveredOrigins.delete(origin);
    if(!discoveredOrigins.has(url.origin)&&discoveredOrigins.size>=16)return false;
    discoveredOrigins.set(url.origin,expires);
    return true;
  };
  host.fetchText=options=>{
    const headers={'Referer':options.referer||meta.baseUrl||'','User-Agent':options.userAgent||MOBILE_UA,...(options.cookie?{'Cookie':options.cookie}:{}),
      ...(options.body?{'Content-Type':'application/json; charset=utf-8'}:{}),...(options.noCache?{'Cache-Control':'no-cache','Pragma':'no-cache'}:{})};
    const addresses=Array.from(new Set([options.url,...(options.mirrors||[])]));let failure;
    for(const address of addresses.slice(0,4)){
      try {check(address);const r=host.fetch({url:address,method:options.body?'POST':'GET',headers,body:options.body,followRedirects:true,timeoutMs:options.timeoutMs,limit:options.limit});return {body:r.body,url:r.url||address};}
      catch(error){failure=error;}
    }
    throw failure||Error('模块没有可用的请求地址');
  };
  host.parseUrl=raw=>call('parseUrl',[String(raw)]);
  host.resolveUrl=(base,path)=>new URL(path,base).href;
  host.dramaId=id=>meta.id+':'+String(id).trim();
  host.chapterId=(id,key)=>meta.id+':'+String(id).trim()+':'+String(key).trim();
  host.preferredSite=()=>meta.baseUrl||'';
  const cache=new Map();let cacheBytes=0;
  host.cacheGet=key=>{const row=cache.get(key);if(!row)return null;if(row.until&&Date.now()>=row.until){cacheBytes-=row.value.length;cache.delete(key);return null;}return row.value;};
  host.cacheSet=(key,value,ttl)=>{const old=cache.get(key);if(old)cacheBytes-=old.value.length;cache.delete(key);if(value==null)return;value=String(value);if(value.length>1024*1024)throw Error('模块缓存过大');while(cache.size>=128||cacheBytes+value.length>4*1024*1024){const k=cache.keys().next().value;cacheBytes-=cache.get(k).value.length;cache.delete(k);}cache.set(key,{value,until:ttl>0?Date.now()+ttl:0});cacheBytes+=value.length;};
  host.loadState=name=>local.get('guo-state',meta.id+':'+name)||'';
  host.saveState=(name,value)=>local.set('guo-state',meta.id+':'+name,String(value));
  host.exclusive=callback=>callback(); // One serialized source worker.
  host.retries=()=>2;
  host.resolveRedirects=urls=>{
    if(!Array.isArray(urls)||urls.length>512)throw Error('跳转清单过大');
    const resolved=new Map();
    return urls.map(address=>{
      if(resolved.has(address))return resolved.get(address);
      // Resolve bounded, declared HTTPS redirects. Never fetch the media body.
      if(resolved.size>=24)return address;
      let result=address;
      try {
        check(address);
        const response=host.fetch({url:address,method:'HEAD',anyStatus:true,followRedirects:false,timeoutMs:2500,limit:1024});
        if([301,302,303,307,308].includes(response.status)&&response.headers.location?.[0]){
          const target=new URL(response.headers.location[0],address);
          if(target.protocol==='https:'&&!target.username&&!target.password&&
             !/^(?:localhost|.*\.local|[\d.]+|\[.*\])$/i.test(target.hostname))result=target.href;
        }
      }catch(_){}
      resolved.set(address,result);return result;
    });
  };
  host.reserve=()=>0;
  host.sleep=ms=>call('sleep',[ms]);
  host.log=()=>{};
  host.toLowerCase=value=>String(value).toLowerCase();
  host.preserveIntegers=text=>{
    let quoted=false,escaped=false,out='';
    for(let i=0;i<text.length;){const c=text[i];if(quoted){out+=c;i++;if(escaped)escaped=false;else if(c==='\\')escaped=true;else if(c==='"')quoted=false;continue;}
      if(c==='"'){quoted=true;out+=c;i++;continue;}
      if(c==='-'||c>='0'&&c<='9'){let j=i+1;while(j<text.length&&/[0-9eE+.\-]/.test(text[j]))j++;const n=text.slice(i,j);out+=/^-?\d+$/.test(n)&&!Number.isSafeInteger(Number(n))?JSON.stringify(n):n;i=j;continue;}out+=c;i++;}return out;
  };
  // Taiquan returns media on a declared host. A CDN redirect is a playback
  // URL, not permission for provider JS to read another site's responses.
  const handoff = {};
  host.isPlaylistHandoff=e=>e===handoff;
  host.fetchPlaylist=options=>{
    if(meta.id==='taiquan'){
      const target=check(options.url);
      if(target.port)throw Error('泰圈播放列表端口不受支持');
      const url=target.href.replace(/^http:/i,'https:');
      const response=host.fetch({url,followRedirects:false,limit:2*1024*1024,
        timeoutMs:8000,acceptStatus:[301,302,303,307,308],headers:{'User-Agent':MOBILE_UA}});
      if([301,302,303,307,308].includes(response.status)){
        const location=response.headers.location?.[0];
        const next=location?new URL(location,url):null;
        if(!next||next.protocol!=='https:'||next.port||next.username||next.password||
            !/^(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*$/i.test(next.hostname)||
            /(?:^|\.)(?:local|internal|localhost|invalid)$/i.test(next.hostname)){
          throw Error('泰圈播放列表跳转地址无效');
        }
        // Let the system player open the original approved HLS resource.
        // No script cookies or authorization headers enter this request.
        handoff.url=url;
        throw handoff;
      }
      return asPlaylist(response);
    }
    return fetchStandardPlaylist(options);
  };
  function fetchStandardPlaylist(options){
    const c=options.credentials||{};
    const response=host.fetch({url:options.url,followRedirects:true,limit:2*1024*1024,
      headers:{Referer:c.referer||options.referer||meta.baseUrl||'','User-Agent':c.userAgent||MOBILE_UA,
        ...(c.cookie?{Cookie:c.cookie}:{}),...(c.origin?{Origin:c.origin}:{})}});
    return asPlaylist(response);
  }
  function asPlaylist(response){
    const playlist=response.body.trimStart();
    if(!/^#EXTM3U(?:\r?\n|$)/.test(playlist)){
      throw Object.assign(Error('站源未返回有效的播放列表，链接可能已失效'),{body:response.body,status:response.status});
    }
    let duration=0;
    for(const m of playlist.matchAll(/#EXTINF:([0-9.]+)/g))duration+=Number(m[1]);
    return {playlist,url:response.url,durationMs:Math.round(duration*1000)};
  };
  host.prepareWebMedia=media=>media;
  host.finishMedia=media=>media;
  return host;
};
globalThis.__adaptGuoModule=function(provider,host,meta){
  const mediaKeyPaths=typeof provider.mediaAuthorization==='function'&&Array.isArray(meta.mediaAuthPaths)
    ?meta.mediaAuthPaths.filter(path=>typeof path==='string'&&/^\/api\/[a-zA-Z0-9_/-]+\/$/.test(path)):[];
  const card=d=>({vod_id:sourceId(d.id),vod_name:d.title||d.name||d.id,vod_pic:d.coverUrl||d.cover||'',vod_content:d.intro||d.desc||'',
    ...(Array.isArray(d.titleAliases)?{qiye_title_aliases:d.titleAliases}:{}),
    vod_remarks:d.remark||((d.totalEpisode||d.episodeCount)?'共'+(d.totalEpisode||d.episodeCount)+'集':''),type_id:d.category||'',qiye_metadata:d});
  const known=new Map();
  const listing=(r,page)=>{for(const d of r.items||[]){known.delete(d.id);known.set(d.id,d);while(known.size>3000)known.delete(known.keys().next().value);}return {list:(r.items||[]).map(card),pagecount:r.hasMore?page+1:page,...(r.warning?{message:r.warning}:{})};};
  const sourceId=id=>String(id).startsWith(meta.id+':')?String(id).slice(meta.id.length+1):String(id);
  // Older Guipian cards are parsed by the module. Some templates reorder
  // attributes, use video-item or put the title on the poster instead.
  function guipianCards(html,page,id) {
    const out=[], seen=new Set();
    const block=/<ul\b[^>]*\bvideo-film-list\b[^>]*>([\s\S]*?)<\/ul>/i.exec(html);
    const attr=(s,k)=>{
      const m=new RegExp('(?:^|\\s)'+k+'\\s*=\\s*(?:"([^"]*)"|\\x27([^\\x27]*)\\x27|([^\\s>]+))','i').exec(s);
      return m?(m[1]||m[2]||m[3]||'').trim().replace(/&amp;/g,'&'):'';
    };
    const clean=s=>s.replace(/<[^>]*>/g,' ').replace(/&nbsp;/g,' ').replace(/\s+/g,' ').trim().slice(0,512);
    for(const a of (block?block[1]:html).matchAll(/<a\b([^>]*)>([\s\S]*?)<\/a\s*>/gi)){
      const href=attr(a[1],'href'), match=/^(?:(?:https?:)?\/\/(?:www\.)?guipianwu\.com)?\/nv\/(\d{1,18})\.html(?:[?#].*)?$/i.exec(href);
      if(!match||seen.has(match[1]))continue;
      const img=/<img\b([^>]*)>/i.exec(a[2])?.[1]||'';
      if(!block&&!img&&!/(?:video-link|video-item|vodlist|thumb)/i.test(a[1]))continue;
      const title=clean(attr(a[1],'title')||attr(img,'alt')||attr(a[1],'aria-label')||
        /<h[1-6]\b[^>]*>([\s\S]*?)<\/h[1-6]>/i.exec(a[2])?.[1]||'');
      if(!title)continue;
      let cover='';
      const raw=attr(img,'data-original')||attr(img,'data-src')||attr(a[1],'data-background')||
        attr(img,'data-background')||attr(img,'src');
      if(raw)try{const u=new URL(raw,meta.baseUrl);if(u.protocol==='https:'&&!u.username&&!u.password)cover=u.href;}catch(_){}
      seen.add(match[1]);out.push({id:host.dramaId(match[1]),title,cover,category:id});
      if(out.length>=500)break;
    }
    return {items:out,hasMore:out.length>0&&(html.includes('/list/'+id+'_'+(page+1)+'.html')||out.length>=24)};
  }
  function classes(){
    const rows=provider.categories(false);
    const values=Array.isArray(rows)?rows:rows?.items||[];
    const entries=values.map(c=>({type_id:c.id,type_name:c.name}));
    if(meta.id==='sorani'){
      if(!entries.some(c=>String(c.type_id)==='7'||c.type_name==='国漫'))entries.push({type_id:'7',type_name:'国漫'});
      entries.unshift({type_id:'sorani:latest:::::',type_name:'全部'});
      entries.push({type_id:'sorani:trending:::::',type_name:'热门'},
        {type_id:'sorani:rating:::::',type_name:'好评'},
        {type_id:'sorani:filters',type_name:'题材与年份筛选'});
    }
    return {class:[...(meta.rankings||[]).map(c=>({type_id:'guo-rank:'+c.id,type_name:c.name})),...entries]};
  }
  // Reuse the signed module's synchronous parser, paging, host allowlist and
  // request limits. Only extend the public GET for this exact catalog call.
  function soraniPage(page,id){
    if(id==='7')id='sorani:latest:7::::';
    if(id==='sorani:filters')id='sorani:latest:::::';
    const parts=id.split(':');
    const [,sort,category,tags,year,initial,status]=parts;
    if(parts.length!==7||!Number.isInteger(page)||page<1||page>100000||
        !['latest','trending','rating'].includes(sort)||!/^(?:\d{1,6})?$/.test(category)||
        !/^[\u4e00-\u9fff]{0,12}$/.test(tags)||!/^(?:20\d\d|19[789]0s|before-1970)?$/.test(year)||
        !/^(?:[A-Z]|0-9)?$/.test(initial)||!/^[013]?$/.test(status))
      throw Error('青空筛选条件无效，请重新选择');
    const fetch=host.fetch;
    let applied=false;
    host.fetch=o=>{
      if(!/^https:\/\/api\.sorani\.cc\/sorani-cms\/api\/video\?/.test(o.url)||
          (o.method||'GET')!=='GET')return fetch(o);
      if(!/^https:\/\/api\.sorani\.cc\/sorani-cms\/api\/video\?(?:page=\d+&size=\d+|size=\d+&page=\d+)$/.test(o.url))
        throw Error('青空目录已更新，请刷新站源');
      const values={enabled:'true',sortMode:sort,sortDesc:'true',categoryId:category,tags,year,initial,status};
      const extra=Object.entries(values).filter(([,v])=>v).map(([k,v])=>k+'='+encodeURIComponent(v)).join('&');
      applied=true;
      return fetch({...o,url:o.url+'&'+extra});
    };
    try{
      const result=provider.catalogPage(page,'');
      if(!applied)throw Error('当前青空版本暂不支持筛选');
      return result;
    }finally{host.fetch=fetch;}
  }
  function catalog(page,category) {
    if(meta.id==='sorani'&&(category.startsWith('sorani:')||
        category==='7'&&meta.version==='1.0.1'))return soraniPage(page,category);
    if(meta.id!=='guipian'||meta.version!=='1.0.1')return provider.catalogPage(page,category);
    const id=String(category||'3');
    if(!/^\d{1,6}$/.test(id)||!Number.isInteger(page)||page<1||page>100000||
        !provider.categories().some(item=>item.id===id))throw Error('鬼片分类无效，请刷新分类');
    const path='/list/'+id+(page>1?'_'+page:'')+'.html';
    const fetch=host.fetchText;
    let parsed,empty=false;
    for(const origin of ['https://guipianwu.com','https://www.guipianwu.com']){
      let html='';
      host.fetchText=o=>{
        if(o.url!=='https://guipianwu.com'+path)return fetch(o);
        const result=fetch({...o,url:origin+path,referer:origin+'/',timeoutMs:6500});
        html=result.body;return result;
      };
      try{
        const result=provider.catalogPage(page,category);
        if(result.items?.length)return result;
        const recovered=guipianCards(html,page,id);
        if(recovered.items.length)return recovered;
        if(page>1)return result;
        empty=true;
      }catch(e){
        if(/HTTP (?:401|402|403|429|451)/.test(e.message))throw e;
        parsed=e;
      }finally{host.fetchText=fetch;}
    }
    if(!empty&&parsed)throw parsed;
    throw Error('鬼片分类页没有可识别的作品，请稍后刷新');
  }
  return {
    home:classes,
    homeVod:()=>listing(catalog(1,''),1),
    category:(id,page)=>listing(id.startsWith('guo-rank:')&&typeof provider.rankingPage==='function'?((r)=>({...r,items:(r.items||[]).map(v=>v.drama)}))(provider.rankingPage(id.slice(9),Number(page)||1)):catalog(Number(page)||1,id||''),Number(page)||1),
    search:(query,quick,page)=>{page=Number(page)||1;if(typeof provider.search==='function')return listing(provider.search(page,query),page);const values=Array.from(known.values()).filter(d=>String(d.title||d.name||'').toLowerCase().includes(query.toLowerCase()));if(known.size===0)throw Error('该站源不支持在线搜索，请先浏览分类');const start=(page-1)*30;return listing({items:values.slice(start,start+30),hasMore:start+30<values.length},page);},
    detail:id=>{const r=provider.detail(sourceId(id));const row=card(r.drama);const lanes=new Map();
      for(const ch of r.chapters||[]){const key=ch.line||ch.lineName||ch.group||'默认线路';if(!lanes.has(key))lanes.set(key,[]);lanes.get(key).push({title:ch.title||'第'+(ch.order||ch.index||lanes.get(key).length+1)+'集',token:JSON.stringify({dramaId:r.drama.id,chapter:ch,...(__descriptor.guoActive?{qiyeGuo:__descriptor.guoActive}:{})})});}
      row.qiye_lanes=Array.from(lanes,([name,episodes])=>({name,episodes}));return {list:[row]};},
    ...(mediaKeyPaths.length?{mediaKey:(address,referer)=>{
      const target=new URL(address),base=new URL(meta.baseUrl);
      if(target.protocol!=='https:'||target.origin!==base.origin||target.username||target.password||
         !mediaKeyPaths.some(path=>target.pathname.startsWith(path)))throw Error('播放密钥地址与站源不符');
      for(let attempt=0;attempt<2;attempt++){
        const {header,value}=provider.mediaAuthorization(target.href,referer);
        if(header!=='X-Preview-Token'||typeof value!=='string'||!value||value.length>4096||/\s/.test(value)){
          throw Error('该源未返回有效播放凭证');
        }
        const result=host.fetch({url:target.href,headers:{Referer:referer,[header]:value},
          followRedirects:false,anyStatus:true,limit:65536,binary:true});
        if(result.status===200&&result.body.length===16)return host.base64Encode(result.body);
        if(attempt===0&&(result.status===401||result.status===403)&&typeof provider.rejectMediaAuthorization==='function'){
          provider.rejectMediaAuthorization(target.href,value);continue;
        }
        throw Error('源站未返回有效播放密钥（HTTP '+result.status+'）');
      }
    }}:{}),
    play:(flag,token)=>{const task=JSON.parse(token);if(!task||typeof task.dramaId!=='string'||!task.chapter)throw Error('模块分集信息无效');
      let media;
      try{media=provider.resolveMedia(task);}
      catch(e){
        if(meta.id!=='taiquan'||!host.isPlaylistHandoff(e))throw e;
        return {parse:0,url:e.url,format:'hls',qiye_module_media:{url:e.url,format:'hls'}};
      }
      const credentials=media.credentials||{};
      return {parse:0,url:media.url,headers:{...(media.referer?{'Referer':media.referer}:{}),...(credentials.referer?{'Referer':credentials.referer}:{}),...(credentials.cookie?{'Cookie':credentials.cookie}:{}),...(credentials.origin?{'Origin':credentials.origin}:{}),...(credentials.userAgent?{'User-Agent':credentials.userAgent}:{})},
        qiye_module_media:{...media,mediaKeyPaths},format:media.playlist?'hls':media.format};}
  };
};
''';
