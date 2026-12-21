'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const crypto=require('node:crypto');
const root=path.join(__dirname,'..');
const bootstrap=/const _bootstrap = r'''([\s\S]*?)''';/.exec(fs.readFileSync(path.join(root,'lib/video_script_runtime.dart'),'utf8'))[1];
const adapter=/const guoModuleAdapter = r'''([\s\S]*?)''';/.exec(fs.readFileSync(path.join(root,'lib/guo_module_adapter.dart'),'utf8'))[1];
function context(code,network,html){
  const context=vm.createContext({__initialKV:'{}',__descriptor:{api:'https://fixture.example/source.js',kind:'catvod'},__cryptoLibrary:'',sendMessage(channel,message){
    assert.equal(channel,'videoHost');const [operation,args]=JSON.parse(message);
    if(operation==='module')return {id:args[0],code};
    if(operation==='headers')return {};
    if(operation==='req'&&network)return network(...args);
    if(operation==='url'){const u=new URL(args[0],args[1]||undefined);return {href:u.href,protocol:u.protocol,hostname:u.hostname,port:u.port,pathname:u.pathname,search:u.search,hash:u.hash,origin:u.origin,username:u.username,password:u.password};}
    if(operation==='guo'){
      const [op,values]=args;
      if(op==='fetch'&&network)return network(...values);
      if(op==='parseHtml'&&html)return html(values[0]);
      if(op==='parseUrl'){
        const [raw]=values;
        const relative=!/^[a-z][a-z0-9+.-]*:/i.test(raw);
        const authority=raw.startsWith('//');
        const u=new URL(raw,'https://parse-fixture.example');
        return {scheme:relative?'':u.protocol.slice(0,-1),host:relative&&!authority?'':u.host,
          hostname:relative&&!authority?'':u.hostname,port:u.port,path:u.pathname,
          query:u.search.slice(1),fragment:u.hash.slice(1),userInfo:!!(u.username||u.password),href:relative?raw:u.href};
      }
      if(op==='utf8Encode')return [...Buffer.from(values[0])];
      if(op==='utf8Decode')return Buffer.from(values[0]).toString();
      if(op==='hexDecode')return [...Buffer.from(values[0],'hex')];
      if(op==='hexEncode')return Buffer.from(values[0]).toString('hex');
      if(op==='base64Decode')return [...Buffer.from(values[0],'base64')];
      if(op==='base64Encode')return Buffer.from(values[0]).toString('base64');
      if(op==='aesCbcDecrypt'){
        const [key,iv,bytes]=values.map(value=>Buffer.from(value));
        const decipher=crypto.createDecipheriv(`aes-${key.length*8}-cbc`,key,iv);
        decipher.setAutoPadding(false);
        return [...Buffer.concat([decipher.update(bytes),decipher.final()])];
      }
      if(op==='sha256'||op==='sha512'||op==='md5')return [...crypto.createHash(op).update(Buffer.from(values[0])).digest()];
      if(op==='randomBytes')return [...crypto.randomBytes(values[0])];
      throw Error('Unexpected utility during source initialization: '+op);
    }
    throw Error('Source initialization must not access the network: '+operation);
  }});
  vm.runInContext(bootstrap+'\n'+adapter,context,{timeout:3000});return context;
}
(async()=>{
  const folder=path.join(root,'source-extensions/guoapp-all-available-v1.2.0');
  const manifest=JSON.parse(fs.readFileSync(path.join(folder,'manifest.json'),'utf8'));
  let loaded=0;
  for(const site of manifest.sites.filter(s=>s.api!=='hongguo.js')){
    const c=context(fs.readFileSync(path.join(folder,site.api),'utf8'));
    await vm.runInContext('__startSource()',c,{timeout:3000});
    assert.equal(vm.runInContext("['home','homeVod','category','search','detail','play'].every(k=>typeof __sourceAPI[k]==='function')",c),true,site.api);
    loaded++;
  }
  assert.equal(loaded,17);
  if (process.env.QIYE_GUO_SNAPSHOT) {
    const snapshot=JSON.parse(fs.readFileSync(process.env.QIYE_GUO_SNAPSHOT,'utf8'));
    let checked=0;
    for (const module of snapshot) {
      assert.equal(crypto.createHash('sha256').update(module.script).digest('hex'),module.digest);
      const active=context(module.script);
      active.__descriptor.guoActive=module.digest;
      await vm.runInContext('__startSource()',active,{timeout:3000});
      assert.equal(vm.runInContext("['home','homeVod','category','search','detail','play'].every(k=>typeof __sourceAPI[k]==='function')",active),true,module.id);
      checked++;
    }
    assert.equal(checked,19);
    console.log('PASS 19 verified Web packages initialized with the mobile JS adapter');
  }
  {
  const source=fs.readFileSync(path.join(folder,'sorani.js'),'utf8');
  const urls=[];
  const c=context(source,(url,opts)=>{
    urls.push(new URL(url));assert.equal(opts.method,'GET');
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:{total:50,records:[{id:321,title:'青空目录',categoryName:'TV番剧'}]}})};
  });
  await vm.runInContext('__startSource()',c);
  const call=(method,...args)=>vm.runInContext('__invokeSource('+JSON.stringify(method)+','+JSON.stringify(args)+')',c);
  const rows=(await call('home',false)).class;
  assert.deepEqual(Array.from(rows,k=>k.type_name),['全部','TV番剧','剧场动画','特摄剧场','国漫','热门','好评','题材与年份筛选']);
  assert.equal(urls.length,0);
  for(const item of rows)await call('category',item.type_id,'1');
  assert.equal(urls[4].searchParams.get('categoryId'),'7');
  assert.equal(urls[5].searchParams.get('sortMode'),'trending');
  const result=await call('category','sorani:rating:1:奇幻:2024:A:0','2');
  const params=urls.at(-1).searchParams;
  for(const [k,v] of Object.entries({page:2,tags:'奇幻',categoryId:1,initial:'A',year:2024,status:0,sortMode:'rating'}))
    assert.equal(params.get(k),String(v),k);
  assert.equal(result.pagecount,3);assert.equal(result.list[0].vod_id,'321');
  const count=urls.length;
  await assert.rejects(async()=>call('category','sorani:latest::奇幻&x=1:::','1'),/筛选/);
  assert.equal(urls.length,count);
  await call('category','2','1');
  assert.equal(urls.at(-1).searchParams.get('categoryId'),'2');
  assert.equal(urls.at(-1).searchParams.has('tags'),false);
  console.log('PASS Sorani combined directory filters, pagination, isolation');
  }
  {
  const gp=fs.readFileSync(path.join(folder,'guipian.js'),'utf8');
  const catalog=async fn=>{
    const c=context(gp,(url,opts)=>({status:200,url,headers:{},content:fn(url,opts)}));
    await vm.runInContext('__startSource()',c);
    return vm.runInContext("__invokeSource('category',['3','1'])",c);
  };
  const rotated=await catalog(()=>'<ul class="row video-list video-film-list">'+
    "<a href='/nv/31.html' class='video-item'><img alt='作品一' data-src='/31.jpg'></a>"+
    '<a href="/nv/31.html" title="重复作品"></a><a href="/nv/32.html" title="作品二" class="video-link"></a>'+
    '<a href="https://untrusted.example/nv/55.html" title="外站"></a></ul><a href="/list/3_2.html">下一页</a>');
  assert.deepEqual(Array.from(rotated.list,x=>x.vod_id),['31','32']);
  assert.equal(rotated.list[0].vod_pic,'https://guipianwu.com/31.jpg');
  assert.equal(rotated.pagecount,2);
  let requests=0;
  const gpAlternate=await catalog(url=>{
    requests++;
    return new URL(url).hostname==='www.guipianwu.com'?
      '<a class="video-link" href="/nv/9.html" title="镜像"></a>':'<html>empty</html>';
  });
  assert.equal(requests,2);assert.equal(gpAlternate.list[0].vod_id,'9');
  await assert.rejects(catalog(()=>'<html></html>'),/没有可识别/);
  const tai=async (address,location)=>{
    const code='const meta={id:"taiquan",hosts:["*.media.example"],baseUrl:"https://source.example"};'+
      'const host=__createGuoHost(meta);module.exports=__adaptGuoModule({resolveMedia(){return host.fetchPlaylist({url:'+
      JSON.stringify(address)+'});}},host,meta)';
    const calls=[];
    const c=context(code,(url,options)=>{
      calls.push(url);assert.equal(options.redirect,false);
      return location?{status:302,url,headers:{location},content:''}:
        {status:200,url,headers:{},content:'#EXTM3U\n#EXTINF:6,\na.ts'};
    });
    await vm.runInContext('__startSource()',c);
    c.task=JSON.stringify({dramaId:'taiquan:5',chapter:{id:'taiquan:5:2'}});
    const response=await vm.runInContext("__invokeSource('play',['',task])",c);
    return {calls,response};
  };
  const inline=await tai('http://a.media.example/v.m3u8');
  assert.deepEqual(inline.calls,['https://a.media.example/v.m3u8']);
  assert.ok(inline.response.qiye_module_media.playlist.startsWith('#EXTM3U'));
  const redirected=await tai('https://a.media.example/movie','https://cdn.example/edge.m3u8');
  assert.deepEqual(redirected.calls,['https://a.media.example/movie']);
  assert.equal(redirected.response.format,'hls');
  assert.equal(redirected.response.url,'https://a.media.example/movie');
  assert(!JSON.stringify(redirected.response).includes('cdn.example'));
  await assert.rejects(tai('https://a.media.example/movie','https://127.0.0.1/blocked'),/跳转地址无效/);
  await assert.rejects(tai('https://stranger.example/movie'),/未声明网络域名/);
  console.log('PASS Guipian old and new card templates, alternate domain, Taiquan declared-host HLS and restricted redirects');
  }
  const fixture=`const host=__createGuoHost({id:'fixture',hosts:['fixture.example'],baseUrl:'https://fixture.example'});
    module.exports=__adaptGuoModule({categories(){return {items:[{id:'topic',name:'题材'}],incomplete:true}},catalogPage(){return {items:[{id:'fixture:123',title:'同一作品'}],hasMore:false}},detail(id){return {drama:{id:host.dramaId(id),title:'同一作品'},chapters:[{id:host.chapterId(id,'7'),title:'第7集',currentEpisode:7}]};},resolveMedia(task){if(task.dramaId!=='fixture:123'||task.chapter.id!=='fixture:123:7')throw Error('identity changed');return {url:'https://fixture.example/7.mp4'};}},host,{id:'fixture'});`;
  const c=context(fixture);await vm.runInContext('__startSource()',c);
  const home=await vm.runInContext("__invokeSource('home',[])",c);assert.equal(home.class[0].type_name,'题材');
  const detail=await vm.runInContext("__invokeSource('detail',['123'])",c);
  assert.equal(detail.list[0].vod_id,'123','old stored work identity must remain stable');
  const token=detail.list[0].qiye_lanes[0].episodes[0].token;
  c.token=token;
  const media=await vm.runInContext("__invokeSource('play',['',token])",c);assert.equal(media.url,'https://fixture.example/7.mp4');
  const json=vm.runInContext(`__createGuoHost({id:'fixture',hosts:[]}).preserveIntegers('{"id":9234567890123456789,"name":"引号\\\\\\"与123"}')`,c);
  assert.equal(JSON.parse(json).id,'9234567890123456789');
  c.__descriptor.guoActive='b'.repeat(64);
  const upgraded=await vm.runInContext("__invokeSource('detail',['123'])",c);
  c.token=upgraded.list[0].qiye_lanes[0].episodes[0].token;
  assert.equal(JSON.parse(c.token).qiyeGuo,'b'.repeat(64));
  assert.equal((await vm.runInContext("__invokeSource('play',['',token])",c)).url,'https://fixture.example/7.mp4');
  assert.equal(vm.runInContext("__createGuoHost({id:'fixture'}).retries()",c),2);
  const requests=[];
  const mirror=context(`const host=__createGuoHost({id:'fixture',hosts:['fixture.example','mirror.example']});module.exports={home(){return host.fetchText({url:'https://fixture.example/api',body:'{"path":"/list"}',mirrors:['https://undeclared.example/api','https://mirror.example/api'],noCache:true});}};`,(url,options)=>{
    requests.push({url,options});if(url.includes('fixture.example'))throw Error('primary unavailable');return {status:200,url,headers:{},content:'ok'};
  });
  await vm.runInContext('__startSource()',mirror);
  assert.equal((await vm.runInContext("__invokeSource('home',[])",mirror)).body,'ok');
  assert.equal(requests.length,2,'undeclared mirror must not be contacted');
  assert.equal(requests[1].options.method,'POST');
  assert.equal(requests[1].options.headers['Content-Type'],'application/json; charset=utf-8');
  assert.equal(requests[1].options.body,'{"path":"/list"}');
  const responseFixture=context(`const host=__createGuoHost({id:'fixture',hosts:['fixture.example']});
    module.exports={home(){return host.fetch({url:'https://fixture.example/fixture',limit:128000});},
      play(){return host.fetchPlaylist({url:'https://fixture.example/playlist'});}};`, (url,options)=>{
    if(url.endsWith('/fixture')){
      assert.equal(options.limit,128000);
      return {status:200,url,headers:{'set-cookie':'first=one; Expires=Wed, 21 Oct 2030 07:28:00 GMT, second=two; Secure'},content:''};
    }
    assert.match(options.headers['User-Agent'],/Mozilla/);
    return {status:200,url,headers:{},content:'\uFEFF#EXTM3U\r\n#EXTINF:1.5,\r\nsegment.ts'};
  });
  await vm.runInContext('__startSource()',responseFixture);
  const cookies=(await vm.runInContext("__invokeSource('home',[])",responseFixture)).headers;
  assert.deepEqual([...cookies['Set-Cookie']],['first=one; Expires=Wed, 21 Oct 2030 07:28:00 GMT','second=two; Secure']);
  assert.equal(cookies['set-cookie'],cookies['Set-Cookie']);
  assert.equal((await vm.runInContext("__invokeSource('play',[])",responseFixture)).durationMs,1500);

  const provider = (name, overrides) => context(fs.readFileSync(path.join(folder,name+'.js'),'utf8')+'\n'+overrides);
  const wild = provider('yeguo', `
    const base=documentApiBase({children:[{tag:'script',attrs:{id:'__NUXT_DATA__'},children:[{text:'[{"apiBaseURL":1},"/api.php"]'}]}]},'https://fixture.example');
    if(base.base!=='https://fixture.example/api.php')throw Error('same-origin API not resolved');
    configuration=()=>({base:base.base});
    call=route=>{if(route!=='/api/theater/exploreList')throw Error('wrong catalog endpoint');
      return {filters:[{key:'theme',options:[{value:'1',name:'Fixture'},{value:'1',name:'Duplicate'}]}]};};`);
  await vm.runInContext('__startSource()',wild);
  const filters=(await vm.runInContext("__invokeSource('home',[])",wild)).class;
  assert.equal(filters.length,1);
  assert.equal(filters[0].type_id,'theme:1');

  const legacy=provider('huangguo-legacy',`module.exports={home(){return {
    poster:legacyCoverURL('/upload/poster.jpg'),
    expired:playlistExpired({message:invalidPlaylistMessage,body:'{"code":5005,"msg":"expired"}'}),
    denied:playlistExpired({message:'源站返回 HTTP 403',body:'{"code":403,"msg":"denied"}'})};}};`);
  await vm.runInContext('__startSource()',legacy);
  const cover=await vm.runInContext("__invokeSource('home',[])",legacy);
  assert.match(cover.poster,/^https:\/\/[^\/]+\/upload\/poster\.jpg$/);
  assert.equal(cover.expired,true);
  assert.equal(cover.denied,false);

  const drama=provider('huangju',`apiGet=()=>({value:{url:'https://cdn.fixture.example/episode.m3u8'},
    headers:{'Set-Cookie':['CloudFront-Policy=fixture-policy','CloudFront-Signature=fixture-signature','CloudFront-Key-Pair-Id=fixture-key']}});`);
  await vm.runInContext('__startSource()',drama);
  drama.token=JSON.stringify({dramaId:'huangju:demo',chapter:{id:'huangju:demo:ep1'}});
  const direct=await vm.runInContext("__invokeSource('play',['',token])",drama);
  assert.equal(direct.url,'https://cdn.fixture.example/episode.m3u8');
  assert.equal(direct.format,'hls');
  assert.match(direct.headers.Cookie,/CloudFront-Signature=fixture-signature/);

  let keyRequests=0;
  const mediaKey=context(`const meta={id:'fixture',hosts:['fixture.example'],baseUrl:'https://fixture.example',mediaAuthPaths:['/api/hls_key/']};
    const host=__createGuoHost(meta);let current='first-token';
    module.exports=__adaptGuoModule({categories(){return [];},
      mediaAuthorization(){return {header:'X-Preview-Token',value:current};},
      rejectMediaAuthorization(address,value){if(value!==current)throw Error('wrong token');current='next-token';}
    },host,meta);`, (url,options)=>{
    assert.equal(url,'https://fixture.example/api/hls_key/demo');
    assert.equal(options.redirect,false);
    assert.equal(options.headers['X-Preview-Token'],keyRequests===0?'first-token':'next-token');
    return {status:++keyRequests===1?403:200,url,headers:{},content:Array(16).fill(42)};
  });
  await vm.runInContext('__startSource()',mediaKey);
  await assert.rejects(vm.runInContext("__invokeSource('mediaKey',['https://wrong.fixture.example/api/hls_key/demo','https://fixture.example/'])",mediaKey),/地址与站源不符/);
  await assert.rejects(vm.runInContext("__invokeSource('mediaKey',['https://fixture.example/other','https://fixture.example/'])",mediaKey),/地址与站源不符/);
  const key=await vm.runInContext("__invokeSource('mediaKey',['https://fixture.example/api/hls_key/demo','https://fixture.example/'])",mediaKey);
  assert.deepEqual(Buffer.from(key,'base64'),Buffer.alloc(16,42));
  assert.equal(keyRequests,2);

  const trend=provider('chaoliu',`loadState=()=>({site:'https://fixture.example'});
    getHtml=()=>'<h1>列表标题</h1><script type="application/ld+json">{"name":"详情标题"}</script>';`);
  await vm.runInContext('__startSource()',trend);
  const aliases=(await vm.runInContext("__invokeSource('detail',['show_content/123/fixture'])",trend)).list[0];
  assert.equal(aliases.vod_id,'show_content/123/fixture');
  assert.deepEqual([...aliases.qiye_title_aliases],['列表标题']);

  const beans=provider('huangdou',`call=(client,route,params)=>{
    if(route!=='/drama/list'||params.cat_id!=='246506'||params.page!=='2')throw Error('wrong category request');
    return { data:{ total_pages:3, list:[{id:'catalog_fixture',name:'示例'}] } };
  };`);
  await vm.runInContext('__startSource()',beans);
  const beanCategories=(await vm.runInContext("__invokeSource('home',[])",beans)).class;
  assert.equal(beanCategories.filter(row=>/^\d+$/.test(row.type_id)).length,6);
  const beanPage=await vm.runInContext("__invokeSource('category',['246506','2'])",beans);
  assert.equal(beanPage.list[0].type_id,'246506');
  assert.equal(beanPage.pagecount,3);

  const separate=provider('jinguoduanju',`apiGet=route=>{
    if(route==='/top-navigation')throw Error('temporary navigation outage');
    return {data:{groups:[{tags:[{id:'42',name:'示例题材'}]}]}};
  };`);
  await vm.runInContext('__startSource()',separate);
  assert.deepEqual(Array.from((await vm.runInContext("__invokeSource('home',[])",separate)).class,row=>row.type_id),['home','heat','tag:42']);
  const jinguoDown=provider('jinguoduanju',`apiGet=route=>{throw Error('fixture unavailable: '+route);};`);
  await vm.runInContext('__startSource()',jinguoDown);
  await assert.rejects(vm.runInContext("__invokeSource('home',[])",jinguoDown),/fixture unavailable: \/dramas/);
  const mirrorRoutes=[];
  const jinguoMirror=context(fs.readFileSync(path.join(folder,'jinguoduanju.js'),'utf8')+`\naccessToken=()=>'';`, (url)=>{
    const u=new URL(url);
    mirrorRoutes.push(u.host+u.pathname);
    return {status:u.host==='jinguoduanju.app'?404:200,url,headers:{},content:
      u.pathname.endsWith('/top-navigation')?'[{"id":"123","name":"示例分类"}]':'[]'};
  });
  await vm.runInContext('__startSource()',jinguoMirror);
  assert.ok((await vm.runInContext("__invokeSource('home',[])",jinguoMirror)).class.some(row=>row.type_id==='nav:123'));
  assert.deepEqual(mirrorRoutes,['jinguoduanju.app/api/v1/top-navigation','jgdj.app/api/v1/top-navigation','jgdj.app/api/v1/filter-config']);

  const trendCategories=(await vm.runInContext("__invokeSource('home',[])",trend)).class;
  assert.equal(trendCategories.length,10);
  assert.equal(trendCategories[0].type_id,'chinese');

  const publishedHost='rotated.fixture.example';
  const pool=Buffer.from(JSON.stringify([publishedHost]));
  for(let i=0;i<pool.length;i++)pool[i]^=107;
  const boxRequests=[];
  const box=context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url)=>{
    boxRequests.push(url);
    if(url.startsWith('https://bh8568.top/'))throw Error('source unavailable');
    if(url.startsWith('https://bh4066.top/'))throw Error('bad URL');
    if(url==='https://beabox.cc/')return {status:200,url,headers:{},content:`__ENC_DOMAINS='${pool.toString('base64')}'; __KEY='k';`};
    assert.equal(url,`https://${publishedHost}/api/configs?platformType=h5`);
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:{homeTags:[{name:'示例'},'第二分类']}})};
  });
  await vm.runInContext('__startSource()',box);
  assert.deepEqual(Array.from((await vm.runInContext("__invokeSource('home',[])",box)).class,row=>row.type_id),['tag:示例','tag:第二分类']);
  assert.equal(boxRequests.length,4);

  const redirectRequests=[];
  const configIv=Buffer.alloc(16,7);
  const configCipher=crypto.createCipheriv('aes-128-cbc',Buffer.from('f6322fa1c064370ea40c8cdc20649f8e','hex'),configIv);
  const protectedConfig=Buffer.concat([configIv,configCipher.update('{"home_tags":"示例一，示例二"}'),configCipher.final()]).toString('hex');
  const boxRedirect=context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url,options)=>{
    redirectRequests.push(url);
    if(url.startsWith('https://bh8568.top/'))throw Error('source unavailable');
    if(url.startsWith('https://bh4066.top/'))throw Error('bad URL');
    if(url==='https://beabox.cc/')return {status:503,url,headers:{},content:'unavailable'};
    if(url==='https://beabox.live/'){
      assert.equal(options.redirect,false);
      return {status:302,url,headers:{location:'https://published.fixture.example/'},content:''};
    }
    assert.equal(url,'https://published.fixture.example/api/configs?platformType=h5');
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
  });
  await vm.runInContext('__startSource()',boxRedirect);
  assert.deepEqual(Array.from((await vm.runInContext("__invokeSource('home',[])",boxRedirect)).class,row=>row.type_name),['示例一','示例二']);
  assert.equal(redirectRequests.length,5);

  const landing=context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url)=>{
    if(url.startsWith('https://bh8568.top/'))throw Error('source unavailable');
    if(url.startsWith('https://bh4066.top/'))throw Error('bad URL');
    if(url==='https://beabox.cc/')return {status:503,url,headers:{},content:'unavailable'};
    if(url==='https://beabox.live/')return {status:200,url,headers:{},content:'正在为您连接'};
    assert.equal(url,'https://published.fixture.example/api/configs?platformType=h5');
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
  },()=>({children:[
    {tag:'meta',attrs:{'http-equiv':'refresh',content:'3;url=https://published.fixture.example/'}},
    {tag:'noscript',children:[{tag:'a',attrs:{href:'javascript:localOnly()'}}]},
  ]}));
  await vm.runInContext('__startSource()',landing);
  assert.equal((await vm.runInContext("__invokeSource('home',[])",landing)).class.length,2);

  const routes=[];
  const failover=context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url,options)=>{
    routes.push(url);
    if(url.startsWith('https://bh8568.top/'))throw Error('source unavailable');
    if(url.startsWith('https://bh4066.top/'))return {status:200,url,headers:{},content:'{"code":200,"data":{}}'};
    if(url==='https://beabox.cc/')return {status:302,url,headers:{location:'https://bh2868.top/'},content:''};
    if(url.startsWith('https://bh2868.top/'))throw Error('The certificate for this server is invalid.');
    if(url==='https://beabox.live/')return {status:200,url,headers:{},content:`正在为您连接 <script>
      const unrelated='https://unrelated.fixture.example';
      const destination='https://working.fixture.example';
      setTimeout(()=>window.location.replace(destination), 3000);
    </script>`};
    assert.equal(url,'https://working.fixture.example/api/configs?platformType=h5');
    assert.equal(options.redirect,false);
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
  },()=>({children:[]}));
  await vm.runInContext('__startSource()',failover);
  for(let reload=0;reload<2;reload++){
    assert.equal((await vm.runInContext("__invokeSource('home',[])",failover)).class.length,2);
  }
  assert.deepEqual(routes,[
    'https://bh8568.top/api/configs?platformType=h5',
    'https://bh4066.top/api/configs?platformType=h5',
    'https://beabox.cc/',
    'https://bh2868.top/api/configs?platformType=h5',
    'https://beabox.live/',
    'https://working.fixture.example/api/configs?platformType=h5',
    'https://working.fixture.example/api/configs?platformType=h5',
  ]);

  // Like the current publisher, this page has ten encoded candidates and no
  // literal target URL. Its browser would choose one from the list at runtime.
  const listing = Array.from({length:10},(_,i)=>`box-${i+1}.fixture.example`);
  const encodedListing = Buffer.from(JSON.stringify(listing)).map(value=>value^107).toString('base64');
  for (const workingIndex of [3, 9, -1]) {
    const visited = [];
    const boxPool = context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url,options)=>{
      const {hostname,pathname} = new URL(url);
      if(hostname==='beabox.cc')throw Error('connection timeout');
      if(hostname==='beabox.live')return {status:200,url,headers:{},content:`正在为您连接 <script>
        window.__ENC_DOMAINS = "${encodedListing}";
        window.__KEY = "k";
      </script>`};
      if(['bh8568.top','bh4066.top','bh8046.top','bh9860.top','bihe102.com','bihe180.com'].includes(hostname))
        throw Error('connection timeout');
      assert.ok(listing.includes(hostname));
      if(pathname==='/api/configs'){
        assert.equal(options.redirect,false);
        assert.ok(options.timeout<=2500);
        visited.push(hostname);
        if(hostname===listing[workingIndex])return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
        if(hostname===listing[0])throw Error('The certificate for this server is invalid.');
        return {status:503,url,headers:{},content:'unavailable'};
      }
      assert.equal(hostname,listing[workingIndex]);
      assert.equal(pathname,'/api/vod/search');
      return {status:200,url,headers:{},content:JSON.stringify({code:200,data:{data:[{vodId:'123',vodName:'目录结果'}]}})};
    });
    await vm.runInContext('__startSource()',boxPool);
    if(workingIndex<0){
      await assert.rejects(async()=>await vm.runInContext("__invokeSource('home',[])",boxPool),
        /证书或握手失败 1 条.*响应无效 9 条.*发布页 beabox\.cc/);
      assert.deepEqual(visited,listing);
    }else{
      const home=await vm.runInContext("__invokeSource('home',[])",boxPool);
      assert.equal(home.class.length,2);
      assert.deepEqual(visited,listing.slice(0,workingIndex+1));
      const catalog=await vm.runInContext("__invokeSource('category',['tag:示例一','1'])",boxPool);
      assert.equal(catalog.list[0].vod_id,'123');
    }
  }

  for (const publishingRedirectWorks of [true,false]) {
    const hosts = [];
    const publishedPool = Buffer.from('["api.box-fixture.example"]').map(value=>value^107).toString('base64');
    const migrated = context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url,options)=>{
      const target = new URL(url);
      const {hostname,pathname} = target;
      hosts.push(hostname);
      assert.equal(target.protocol,'https:');
      if(hostname==='beabox.cc'&&publishingRedirectWorks)
        return {status:301,url,headers:{location:'https://bihe102.com/'},content:''};
      if(['beabox.cc','beabox.live','bh8568.top'].includes(hostname))throw Error('HTTPS 证书不受系统信任');
      if(hostname==='bh4066.top')throw Error('connection timeout');
      if(hostname==='bihe102.com'){
        assert.equal(pathname,'/','the replacement publisher is not a CMS API');
        assert.equal(options.redirect,false);
        return {status:200,url,headers:{},content:`window.__ENC_DOMAINS='${publishedPool}';window.__KEY='k';`};
      }
      assert.equal(url,'https://api.box-fixture.example/api/configs?platformType=h5');
      return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
    });
    await vm.runInContext('__startSource()',migrated);
    assert.equal((await vm.runInContext("__invokeSource('home',[])",migrated)).class.length,2);
    assert.deepEqual(hosts,['bh8568.top','bh4066.top','beabox.cc','beabox.live','bihe102.com','api.box-fixture.example']);
  }

  // Reproduce the reported device state: all four publishers fail TLS and
  // the known API lines time out or fail TLS. The bundled pool remains usable.
  const offlinePublishers=new Set(['beabox.cc','beabox.live','bihe102.com','bihe180.com']);
  const offlineRequests=[];
  const boxOffline=context(fs.readFileSync(path.join(folder,'beabox.js'),'utf8'),(url)=>{
    const target=new URL(url);
    const {hostname,pathname}=target;
    offlineRequests.push(hostname);
    assert.equal(target.protocol,'https:');
    if(offlinePublishers.has(hostname)||hostname==='bh8568.top'||hostname==='bh8046.top')
      throw Error('HTTPS 证书不受系统信任');
    if(hostname!=='bh6551.top')throw Error('connection timeout');
    if(pathname==='/api/configs')
      return {status:200,url,headers:{},content:JSON.stringify({code:200,data:protectedConfig})};
    assert.equal(pathname,'/api/vod/search');
    return {status:200,url,headers:{},content:JSON.stringify({code:200,data:{data:[{vodId:'123',vodName:'目录结果'}]}})};
  });
  await vm.runInContext('__startSource()',boxOffline);
  assert.equal((await vm.runInContext("__invokeSource('home',[])",boxOffline)).class.length,2);
  assert.equal((await vm.runInContext("__invokeSource('category',['tag:示例一','1'])",boxOffline)).list[0].vod_id,'123');
  assert.deepEqual(offlineRequests.slice(-2),['bh6551.top','bh6551.top']);
  for(const publisher of offlinePublishers)assert.ok(offlineRequests.includes(publisher));

  const genreRequests=[];
  let revision=1;
  const genre=context(fs.readFileSync(path.join(folder,'missav.js'),'utf8'),(url)=>{
    genreRequests.push(url);
    if(url==='https://missav.live/cn/genres')return {status:200,url,headers:{},content:'index-'+revision++};
    const path=new URL(url).pathname;
    return {status:path.startsWith('/dm1/')&&new URL(url).searchParams.has('page')?404:200,url,headers:{},content:'catalog'};
  },(body)=>({children:body.startsWith('index-')?[
    {tag:'a',attrs:{href:`/dm${body.slice(-1)}/cn/genres/example%20tag/?sort=latest`},children:[{text:'示例分类'}]},
    {tag:'a',attrs:{href:'https://other.fixture.example/cn/genres/foreign'},children:[{text:'其他站点'}]},
  ]:[]}));
  await vm.runInContext('__startSource()',genre);
  const genres=(await vm.runInContext("__invokeSource('home',[])",genre)).class;
  assert.deepEqual(Array.from(genres,row=>row.type_id),['example%20tag']);
  await vm.runInContext("__invokeSource('category',['example%20tag','1'])",genre);
  await vm.runInContext("__invokeSource('category',['example%20tag','2'])",genre);
  assert.deepEqual(genreRequests,[
    'https://missav.live/cn/genres',
    'https://missav.live/dm1/cn/genres/example%20tag/?sort=latest',
    'https://missav.live/dm1/cn/genres/example%20tag/?sort=latest&page=2',
    'https://missav.live/cn/genres',
    'https://missav.live/dm2/cn/genres/example%20tag/?sort=latest&page=2',
  ]);

  const watchRequests=[];
  const watchUuid='5653852d-fa09-4d77-890b-59c6e8ed7763';
  const capturedWatch='https://missav.live/dm4/cn/fixture-1';
  const canonicalWatch='https://www.missav.live/dm5/cn/fixture-1';
  const mediaUrl=`https://c.surrit.com/${watchUuid}/1280x720/video.m3u8?sig=a%2Fb&expires=42`;
  const watch=context(fs.readFileSync(path.join(folder,'missav.js'),'utf8'),(url)=>{
    watchRequests.push(url);
    if(url==='https://missav.live/cn/new?page=1')return {status:200,url,headers:{},content:'watch-list'};
    if(url===capturedWatch)return {status:200,url:canonicalWatch,headers:{},content:'watch-details'};
    assert.equal(url,canonicalWatch);
    return {status:200,url,headers:{},content:'watch-media'};
  },(body)=>({children:body==='watch-list'?[
    {tag:'div',attrs:{class:'thumbnail group'},children:[
      {tag:'a',attrs:{href:'https://external.fixture.example/cn/foreign'},children:[]},
      {tag:'a',attrs:{href:'/dm4/cn/fixture-1'},children:[]},
    ]},
  ]:body==='watch-details'?[{tag:'h1',children:[{text:'FIXTURE-1'}]}]:[
    {tag:'script',children:[{text:`let hlsUrl = "${mediaUrl.replaceAll('/','\\/').replace('&','\\u0026')}";`}]},
  ]}));
  await vm.runInContext('__startSource()',watch);
  const watchCards=(await vm.runInContext("__invokeSource('category',['','1'])",watch)).list;
  assert.deepEqual(Array.from(watchCards,row=>row.vod_id),['fixture-1']);
  const watchDetail=await vm.runInContext("__invokeSource('detail',['fixture-1'])",watch);
  watch.token=watchDetail.list[0].qiye_lanes[0].episodes[0].token;
  assert.equal(JSON.parse(watch.token).chapter.pageUrl,canonicalWatch);
  const watchMedia=await vm.runInContext("__invokeSource('play',['',token])",watch);
  assert.equal(watchMedia.url,mediaUrl);
  assert.equal(watchMedia.headers.Referer,canonicalWatch);
  assert.match(watchMedia.headers['User-Agent'],/Mozilla/);
  assert.deepEqual(watchRequests,['https://missav.live/cn/new?page=1',capturedWatch,canonicalWatch]);

  const playlistUrl=`https://surrit.com/${watchUuid}/playlist.m3u8`;
  const packedWatch=context(fs.readFileSync(path.join(folder,'missav.js'),'utf8'),(url,options)=>{
    if(url===canonicalWatch)return {status:200,url,headers:{},content:'watch-player'};
    assert.equal(url,playlistUrl);
    assert.equal(options.headers.Referer,canonicalWatch);
    return {status:200,url,headers:{},content:'#EXTM3U\n#EXTINF:1,\nfixture.ts'};
  },()=>({children:[{tag:'script',children:[{text:`const playerDictionary = '${watchUuid}||seek|duration';`}]}]}));
  await vm.runInContext('__startSource()',packedWatch);
  packedWatch.token=watch.token;
  const verifiedMedia=await vm.runInContext("__invokeSource('play',['',token])",packedWatch);
  assert.equal(verifiedMedia.url,playlistUrl);
  assert.equal(verifiedMedia.format,'hls');
  console.log('17 pinned modules loaded; category envelopes, episode identities and large integer parsing passed');
  console.log('Provider fixtures passed for category discovery, cover paths, playlist credentials, direct HLS and detail titles');
  console.log('Category regressions passed for Huangdou, Jinguo, Chaoliu, Beabox and MissAV');
  console.log('Beabox bad-URL recovery and MissAV direct playback regressions passed');
})().catch(error=>{console.error(error);process.exitCode=1;});
