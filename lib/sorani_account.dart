import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'models.dart';

/// The source only selects an episode. Neither the Web backend nor JS workers
/// receive passwords, verification responses, session cookies or bearer tokens.
class SoraniAccount {
  static const _store = FlutterSecureStorage();
  static const _site = 'https://www.sorani.net';
  static const _api = 'api.sorani.cc';
  static const _root = '/sorani-cms/api';
  final String key;
  final Future<bool> Function() active;
  final http.Client? transport;
  final Future<String?> Function()? read;
  final Future<void> Function(String?)? write;
  static final _queues = <String, Future<void>>{};

  SoraniAccount(String owner, String source, this.active,
      {this.transport, this.read, this.write})
      : key = 'qiye.sorani.${sha256.convert(utf8.encode(jsonEncode([owner,source])))}';

  Future<T> _serial<T>(Future<T> Function() task) async {
    final previous = _queues[key];
    final done = Completer<void>();
    _queues[key] = done.future;
    try {
      if (previous != null) await previous;
      await _check();
      return await task();
    } finally {
      done.complete();
      if (identical(_queues[key],done.future)) _queues.remove(key);
    }
  }

  Future<void> _check() async {
    if (!await active()) throw const FormatException('账号或短剧源已变更，请重新打开青空');
  }

  Future<Map> _session() async {
    final data = read == null ? await _store.read(key:key) : await read!();
    if (data == null) return const {};
    try {
      final row = jsonDecode(data);
      if (row is Map && _valid(row['token']) && _valid(row['refreshToken'])) return row;
    } on FormatException { /* A damaged session requires another login. */ }
    return const {};
  }

  bool _valid(Object? value) => value is String && value.isNotEmpty &&
      value.length <= 8192 && !RegExp(r'[\s\x00-\x1f]').hasMatch(value);
  Future<void> _save(Map? row) async {
    await _check();
    final data = row == null ? null : jsonEncode(row);
    if (write != null) {
      await write!(data);
    } else if (data == null) {
      await _store.delete(key:key);
    } else {
      await _store.write(key:key,value:data);
    }
  }

  Future<bool> signedIn() => _serial(() async => (await _session()).isNotEmpty);

  Future<Map> _request(String path,{Map? body,String? token,Map<String,String>? query}) async {
    await _check();
    final client = transport ?? http.Client();
    try {
      final req = http.Request(body == null ? 'GET' : 'POST', Uri.https(_api,_root+path,query))
        ..followRedirects=false
        ..headers.addAll({'Accept':'application/json','Origin':_site,'Referer':'$_site/',
          'Accept-Language':'zh-CN,zh;q=0.9',
          if (token != null) 'Authorization':'Bearer $token'});
      if (body != null) {
        req.headers['Content-Type']='application/json; charset=utf-8';
        req.bodyBytes=utf8.encode(jsonEncode(body));
      }
      final response=await client.send(req).timeout(const Duration(seconds:14));
      if (response.statusCode==401) throw const _Expired();
      if (response.statusCode>=300 && response.statusCode<400) {
        throw const FormatException('青空接口发生跳转，已停止请求');
      }
      final limit=path.endsWith('/generate')?2097152:path.startsWith('/video/')?8388608:262144;
      final bytes=BytesBuilder(copy:false);
      await for (final part in response.stream.timeout(const Duration(seconds:8))) {
        if (part.length+bytes.length>limit) throw const FormatException('青空响应过大');
        bytes.add(part);
      }
      dynamic decoded;
      try { decoded=jsonDecode(utf8.decode(bytes.takeBytes())); }
      on FormatException { throw const FormatException('青空接口未返回有效数据'); }
      await _check();
      if (decoded is! Map) throw const FormatException('青空接口返回格式不符');
      final code='${decoded['code'] ?? 200}';
      if (code=='401') throw const _Expired();
      if (response.statusCode!=200 || code!='200') {
        throw FormatException(path.endsWith('/verify') ? '拼图验证未通过，请重试'
          : path.endsWith('/login') ? '青空登录未成功，请核对账号和密码后重试'
          : '青空未允许此次请求（HTTP ${response.statusCode}）');
      }
      final payload=decoded.containsKey('data')?decoded['data']:decoded;
      return payload is Map?payload:const {};
    } on FormatException { rethrow; }
    catch (_) { throw const FormatException('连接青空超时或网络异常，请稍后重试'); }
    finally { if (transport == null) client.close(); }
  }

  Future<SoraniPuzzle> puzzle() async => SoraniPuzzle(await _request(
    '/auth/behavior-captcha/generate',query:const {'scene':'login'},body:const {}));

  Future<void> login(String name,String password,SoraniPuzzle challenge,Map track) =>
      _serial(() async {
        if (name.trim().isEmpty || name.length>128 || password.isEmpty || password.length>128) {
          throw const FormatException('请填写青空账号和密码');
        }
        final proof=await _request('/auth/behavior-captcha/verify',
          query:const {'scene':'login'},body:{'id':challenge.id,'data':track});
        if (!_valid(proof['token'])) throw const FormatException('请重新完成验证');
        try {
          final row=await _request('/auth/login',body:{
            'identifier':name.trim(),'password':password,'captchaToken':proof['token']});
          await _save(_tokens(row));
        } on _Expired { throw const FormatException('请核对青空账号和密码后重试'); }
      });

  Map<String,String> _tokens(Map row) {
    if (!_valid(row['token']) || !_valid(row['refreshToken'])) {
      throw const FormatException('青空登录凭证无效，请重新登录');
    }
    return {'token':row['token'],'refreshToken':row['refreshToken']};
  }
  Future<void> logout() => _serial(() async {
    final row=await _session();
    await _save(null);
    if (row.isNotEmpty) {
      try { await _request('/auth/logout',body:const {},token:row['token']); }
      catch (_) { /* Local sign-out must also work offline. */ }
    }
  });

  static String? episodeId(String film,Map task) {
    final chapter=task['chapter'];
    if (!RegExp(r'^\d{1,64}$').hasMatch(film)||task['dramaId']!='sorani:$film'||
        chapter is! Map || chapter['source']!='sorani') return null;
    final prefix='sorani:$film:';
    final id=chapter['id'];
    if (id is! String || !id.startsWith(prefix)) return null;
    final episode=id.substring(prefix.length);
    return RegExp(r'^\d{1,64}$').hasMatch(episode) &&
        chapter['videoUrl']=='sorani-play://$episode' ? episode:null;
  }

  Future<MediaLink> play(String episode) => _serial(() async {
    if (!RegExp(r'^\d{1,64}$').hasMatch(episode)) throw const FormatException('青空分集标识无效');
    var session=await _session();
    Future<Map> load() async {
      final row=await _request('/video/episode/$episode/play',token:session['token'],
        query:const {'lineCode':'anime_jp_m3u8'});
      if (row['canPlay']==false && '${row['message']}'.contains('登录')) throw const _Expired();
      return row;
    }
    Map row;
    try { row=await load(); }
    on _Expired {
      if (session.isEmpty) throw const _Expired();
      try {
        session=_tokens(await _request('/auth/refresh',body:const {},token:session['refreshToken']));
        await _save(session);
        row=await load();
      } on _Expired { await _save(null); rethrow; }
    }
    return mediaFrom(row);
  });

  Future<Map?> authenticatedDetail(String film) => _serial(() async {
    if (!RegExp(r'^\d{1,64}$').hasMatch(film)) throw const FormatException('青空作品编号无效');
    var session=await _session();
    if (session.isEmpty) return null;
    Future<Map> load() => _request('/video/$film',token:session['token']);
    try { return await load(); }
    on _Expired {
      try {
        session=_tokens(await _request('/auth/refresh',body:const {},token:session['refreshToken']));
        await _save(session);
        return await load();
      } on _Expired { await _save(null); rethrow; }
    }
  });

  static MediaLink mediaFrom(Map row) {
    if (row['canPlay']==false) throw const FormatException('青空暂未授权播放本集');
    final url=[row['playUrl'],row['url'],row['hls']].whereType<String>()
        .map((v)=>v.trim()).where((v)=>v.isNotEmpty).firstOrNull;
    final uri=url==null?null:Uri.tryParse(url);
    if (uri==null || uri.scheme!='https' || uri.hasPort || uri.userInfo.isNotEmpty ||
        !RegExp(r'^(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*$').hasMatch(uri.host)||
        RegExp(r'\.(local|localhost|internal|invalid)$').hasMatch(uri.host)) {
      throw const FormatException('青空未返回有效的 HTTPS 视频地址');
    }
    final hls=row['hls']==true || row['hls']==url || RegExp(r'\.(m3u8|hls)$',caseSensitive:false).hasMatch(uri.path);
    return MediaLink(uri,const {'Referer':'$_site/'},
      format:hls?MediaStreamFormat.hls:MediaStreamFormat.unknown);
  }
}

class _Expired extends FormatException {
  const _Expired():super('请登录青空账号后播放，已登录的账号可能已失效');
}

class SoraniPuzzle {
  final String id;
  final Uint8List background,piece;
  final int width,height,pieceWidth,pieceHeight;
  SoraniPuzzle(Map row)
      : id='${row['id']??''}',background=_image(row['backgroundImage']),piece=_image(row['templateImage']),
        width=_size(row['backgroundImageWidth']),height=_size(row['backgroundImageHeight']),
        pieceWidth=_size(row['templateImageWidth']),pieceHeight=_size(row['templateImageHeight']) {
    if (row['type']!='SLIDER'||!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id)||
        pieceWidth>=width || pieceHeight>height) throw const FormatException('青空拼图格式不支持，请刷新');
  }
  static int _size(dynamic v) {
    final n=int.tryParse('$v')??0;
    if(n<1||n>4000) throw const FormatException('青空拼图尺寸异常');
    return n;
  }
  static Uint8List _image(dynamic value) {
    if (value is! String || !RegExp(r'^data:image/(png|jpeg|webp);base64,').hasMatch(value) ||
        value.length>2097152) throw const FormatException('青空没有返回拼图图片');
    final result=base64Decode(value.substring(value.indexOf(',')+1));
    if(result.isEmpty)throw const FormatException('青空拼图为空');
    return result;
  }
}
