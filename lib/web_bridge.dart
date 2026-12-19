import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'device_identity.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'backend.dart';
import 'privacy_state.dart';

/// Optional account-scoped connection to the user's existing 栖页 web app.
/// Playback never uses this cookie for external source URLs.
class SessionEnded implements Exception { final String message; const SessionEnded(this.message); @override String toString()=>message; }
class QiyeWebHttpError extends FormatException {
  const QiyeWebHttpError(this.status, String message) : super(message);
  final int status;
}
class QiyeSourceUnavailable extends FormatException {
  const QiyeSourceUnavailable(super.message);
}

class QiyeWebBridge {
  static final sessionEnded=StreamController<String>.broadcast();
  final Uri base;
  final String session;
  final http.Client client;
  QiyeWebBridge(this.base, this.session, {http.Client? client}) : client = client ?? http.Client();

  static Uri normalize(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !['http', 'https'].contains(uri.scheme) || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw const FormatException('请填写栖页网页的完整 HTTP / HTTPS 地址');
    }
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/*$'), '/'));
  }
  Uri endpoint(String route, [Map<String, String>? query]) =>
    base.resolve('bridge/$route').replace(queryParameters: query);

  static Future<({QiyeWebBridge bridge, String username})> login(String rawBase, String username,
      String password, {http.Client? client}) async {
    final base = normalize(rawBase), used = client ?? http.Client();
    try {
      final req = http.Request('POST', base.resolve('bridge/login'))
        ..followRedirects = false
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode({'username': username.trim(), 'password': password, 'mode': 'original',...await DeviceIdentity.fields()});
      final result = await used.send(req).then(http.Response.fromStream).timeout(const Duration(seconds: 25));
      final body = _decode(result);
      final raw = result.headers['set-cookie'] ?? '';
      final match = RegExp(r'(?:^|,\s*)qy_sid=([A-Za-z0-9_-]{16,128})').firstMatch(raw);
      if (match == null || body['ok'] != true) throw const FormatException('栖页网页未返回有效登录状态');
      return (bridge: QiyeWebBridge(base, match[1]!, client: used),
        username: '${body['upstreamUsername'] ?? body['username'] ?? ''}');
    } catch (_) { used.close(); rethrow; }
  }
  static Map<String, dynamic> _decode(http.Response result) {
    if (result.statusCode >= 300 && result.statusCode < 400) {
      throw const FormatException('网页地址发生跳转，请填写最终的网页地址');
    }
    dynamic body;
    try { body = jsonDecode(utf8.decode(result.bodyBytes)); }
    catch (_) { throw const FormatException('栖页网页没有返回正确的数据，请检查网页地址'); }
    if(result.statusCode==401 && body is Map && body['code']=='SESSION_ENDED'){throw const SessionEnded('此设备已下线，请重新登录');}
    if (body is Map && ['SOURCE_NOT_VISIBLE', 'SOURCE_CATEGORY_BLOCKED', 'SECTION_HIDDEN'].contains(body['code'])) {
      throw QiyeSourceUnavailable('${body['error'] ?? '该栏目或书源不可用'}');
    }
    if (result.statusCode >= 400) {
      throw QiyeWebHttpError(result.statusCode, body is Map ? '${body['error'] ?? '网页服务返回 HTTP ${result.statusCode}'}' : '网页服务返回 HTTP ${result.statusCode}');
    }
    if (body is! Map) throw const FormatException('栖页网页返回的数据格式不正确');
    return Map<String, dynamic>.from(body);
  }
  Future<Map<String, dynamic>> request(String route, {Map<String, String>? query, Map<String, dynamic>? body,
      Duration timeout = const Duration(seconds: 25)}) async {
    final req = http.Request(body == null ? 'GET' : 'POST', endpoint(route, query))
      ..followRedirects = false
      ..headers['Cookie'] = 'qy_sid=$session';
    if (body != null) { req.headers['Content-Type'] = 'application/json'; req.body = jsonEncode(body); }
    final response = await client.send(req).then(http.Response.fromStream).timeout(timeout);
    try{return _decode(response);}on SessionEnded{sessionEnded.add(session);rethrow;}
  }
  Future<Uint8List?> libraryCover(String key) async {
    final req = http.Request('GET', endpoint('app/library/cover', {'key': key}))
      ..followRedirects = false
      ..headers['Cookie'] = 'qy_sid=$session';
    final response = await client.send(req).timeout(const Duration(seconds: 7));
    const limit = 2 * 1024 * 1024;
    if (response.statusCode != 200 || (response.contentLength ?? 0) > limit ||
        !const {'image/png', 'image/jpeg', 'image/webp', 'image/gif'}.contains(response.headers['content-type'])) {
      final subscription = response.stream.listen((_) {});
      await subscription.cancel();
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(const Duration(seconds: 7))) {
      if (bytes.length + chunk.length > limit) return null;
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }
  Future<bool> revokeDevice(String id)async{final result=await request('account/devices/revoke',body:{'id':id});final current=result['current']==true;if(current)sessionEnded.add(session);return current;}
  Future<Map<String, dynamic>> preferences() => request('user-preferences', query: const {'dramaPackages': '1'});
  Future<Map<String, dynamic>> savePreferences(Map<String, dynamic> fields) =>
      request('user-preferences', query: const {'dramaPackages': '1'}, body: fields);
  Future<List<Map<String, dynamic>>> filmSources() async {
    final data = await request('film/sources');
    if (data['items'] is! List) throw const FormatException('网页影视源列表格式不正确');
    return (data['items'] as List).whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  }
  void close() => client.close();
}

class QiyeWebStore {
  static const defaultAddress = 'https://vip.minyue.de5.net:99/';
  static String _urlKey(String scope) => 'qiye_web_url_$scope';
  static String _cookieKey(String scope, String url) => 'qiye_web_cookie_${base64Url.encode(utf8.encode('$scope|$url'))}';
  static Future<String> address() async => defaultAddress;
  static Future<void> save(QiyeWebBridge bridge, {String? scope}) async {
    final key = scope ?? await Prefs.currentScope(), url = bridge.base.toString();
    await Prefs.vault.write(key: _cookieKey(key, url), value: bridge.session);
    await (await SharedPreferences.getInstance()).setString(_urlKey(key), url);
  }
  static Future<QiyeWebBridge?> current({http.Client? client}) async {
    final scope = await Prefs.currentScope();
    if (PrivacySpace.isLocalOnly(scope)) return null;
    return _forAccount(scope, client: client);
  }

  static Future<QiyeWebBridge?> childSourceAdmin() async {
    final scope = await Prefs.currentScope();
    if (!PrivacySpace.isPrivate(scope) || PrivacySpace.isGuest(scope)) return null;
    return _forAccount(PrivacySpace.accountOf(scope), childSourceOnly: true);
  }

  static Future<QiyeWebBridge?> privateSources() async {
    final scope = await Prefs.currentScope();
    if (!PrivacySpace.isPrivate(scope) || PrivacySpace.isGuest(scope)) return null;
    final owner = PrivacySpace.accountOf(scope);
    final connection = await _forAccount(owner);
    if (connection == null) return null;
    return _PrivateSourceBridge(connection, scope);
  }

  static Future<QiyeWebBridge?> playbackPreferences(String owner) =>
      _accountWriter(owner, 'app/playback-preferences');

  static Future<QiyeWebBridge?> privacyAccess(String owner) =>
      _accountWriter(owner, 'app/privacy-access');

  static Future<QiyeWebBridge?> privateLibraryRecords(String owner) =>
      _accountWriter(owner, 'app/private-library-records');

  static Future<QiyeWebBridge?> _accountWriter(String owner, String route) async {
    if (PrivacySpace.isLocalOnly(owner) || await Prefs.guest() ||
        owner != await Prefs.signedInScope()) return null;
    final connection = await _forAccount(owner);
    if (connection == null) return null;
    return _AccountWriteBridge(connection.base, connection.session, owner, route, connection.client);
  }

  static Future<QiyeWebBridge?> _forAccount(String scope,
      {http.Client? client, bool childSourceOnly = false}) async {
    const raw = defaultAddress;
    final base = QiyeWebBridge.normalize(raw);
    final cookie = await Prefs.vault.read(key: _cookieKey(scope, base.toString()));
    if (cookie == null || !RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(cookie)) return null;
    return childSourceOnly ? _ChildSourceBridge(base, cookie, scope) : QiyeWebBridge(base, cookie, client: client);
  }
  static Future<bool> isCurrent(String session)async{if(await Prefs.guest())return false;final bridge=await _forAccount(await Prefs.signedInScope());try{return bridge?.session==session;}finally{bridge?.close();}}
  static Future<void> clear({String? owner}) async {
    final scope = owner ?? await Prefs.signedInScope();
    final prefs = await SharedPreferences.getInstance(), raw = prefs.getString(_urlKey(scope)) ?? '';
    if (raw.isNotEmpty) await Prefs.vault.delete(key: _cookieKey(scope, raw));
    await prefs.remove(_urlKey(scope));
  }
}


class _ChildSourceBridge extends QiyeWebBridge {
  _ChildSourceBridge(super.base, super.session, this.owner);
  final String owner;

  @override
  Future<Map<String, dynamic>> request(String route, {Map<String, String>? query,
      Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 25)}) async {
    const routes = {'account/children', 'account/children/options',
      'account/children/category-options', 'account/children/policy'};
    if (PrivacySpace.instance.owner != owner || !routes.contains(route)) {
      throw const FormatException('请在隐藏空间管理子账号的可用源');
    }
    return super.request(route, query: query, body: body, timeout: timeout);
  }
}


class _AccountWriteBridge extends QiyeWebBridge {
  _AccountWriteBridge(Uri base, String session, this.owner, this.allowedRoute, http.Client client)
      : super(base, session, client: client);
  final String owner, allowedRoute;

  @override
  Future<Map<String, dynamic>> request(String route, {Map<String, String>? query,
      Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 25)}) async {
    if (route != allowedRoute || await Prefs.guest() ||
        owner != await Prefs.signedInScope() || !await QiyeWebStore.isCurrent(session)) {
      throw const FormatException('当前账号已切换');
    }
    return super.request(route, query: query, body: body, timeout: timeout);
  }
}


class _PrivateSourceBridge extends QiyeWebBridge {
  _PrivateSourceBridge(QiyeWebBridge bridge, this.scope)
      : super(bridge.base, bridge.session, client: bridge.client);
  final String scope;
  static const routes = {
    'app/state', 'app/source-rules', 'app/search-source', 'app/film/sources', 'app/film/package', 'app/drama/package', 'app/drama/guo', 'app/drama/domain', 'app/drama/domain/confirm', 'app/drama/sorani', 'film/sources',
    'app/live/sources', 'app/private-source-defaults', 'discover', 'discover-refresh', 'explore', 'chapters', 'content',
  };

  @override
  Future<Map<String, dynamic>> request(String route, {Map<String, String>? query,
      Map<String, dynamic>? body, Duration timeout = const Duration(seconds: 25)}) async {
    if (scope != await Prefs.currentScope() || !routes.contains(route)) {
      throw const FormatException('隐藏空间账号源会话已关闭');
    }
    return super.request(route, query: {...?query, 'space':'private'}, body: route == 'content' && body != null
        ? {...body, 'prepare': true} : body, timeout: timeout);
  }
}
