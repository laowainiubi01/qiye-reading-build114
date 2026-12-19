import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A bounded request recipe delivered with the account's existing source ZIP.
/// No executable or account credential is installed by this mechanism.
class HongguoSourcePolicy {
  static const routeNames = ['mobile-v5', 'video-tab', 'preload', 'mobile-backup'];
  static const upstreamRepositories = <String, String>{
    'sfytj': 'sfytj/hongguo',
    'yangbin1322': 'yangbin1322/hongguo-player',
    'xanerix': 'Xanerix/guoapp',
    'jackotom': 'jackotom/hongguo-drama',
    'n3urda': 'N3urda/hongguoTV',
    'zfdang': 'zfdang/hongguo-open-player',
    'never88gone': 'never88gone/THLRedGuo',
  };
  // Only the exact obsolete bundled recipe is replaced; custom source rules stay authoritative.
  static Map<String, dynamic> _current(Map<String, dynamic> policy) {
    final routes = policy['routes'];
    bool oldRoute(dynamic route) {
      if (route is! Map ||
          !const ['mobile-v5', 'video-tab'].contains(route['name']) ||
          route['method'] != 'GET' ||
          route['signer'] != 'v5' ||
          route['parser'] != 'tab' ||
          route['medusaField21'] != 369 ||
          route['medusaProfile'] != 'legacy' ||
          route['query'] is! List) {
        return false;
      }
      String? value(String key) {
        for (final pair in route['query'] as List) {
          if (pair is List && pair.length == 2 && pair[0] == key) {
            return '${pair[1]}';
          }
        }
        return null;
      }
      return value('version_code') == '74732' &&
          value('version_name') == '7.4.7.32';
    }

    final obsolete74732 = policy['revision'] == 'hongguo-74732-20261203' &&
        routes is List &&
        routes.length == 2 &&
        routes.map((route) => route is Map ? route['name'] : null).toSet()
            .containsAll(const ['mobile-v5', 'video-tab']) &&
        routes.every(oldRoute);
    return const {
      // Stock v1 may still be mounted by the Web server. Do not match by
      // version label alone, since a user may have customized that policy.
      '731ad55dd77d8e381e559bfc9617d17a965c0527d6e60b355aba4b99f7e21d97',
      'e75e3d222cfbe071562ae6b4800934deb9e60b621fd5fadec756ab116308325d',
      'a009975887687dc0c61c56d878237c9bd4a14d5fd5ace5410fa20e7302e9e6a5',
    }.contains(fingerprint(policy)) || obsolete74732
        ? const {}
        : policy;
  }

  static String fingerprint(Map<String, dynamic> value) {
    Object? sorted(Object? v) => v is Map
        ? {
            for (final k in (v.keys.cast<String>().toList()..sort()))
              k: sorted(v[k]),
          }
        : v is List
        ? v.map(sorted).toList()
        : v;
    return sha256.convert(utf8.encode(jsonEncode(sorted(value)))).toString();
  }

  static Map<String, dynamic> parse(String text) {
    if (utf8.encode(text).length > 32768)
      throw const FormatException('红果播放规则超过大小限制');
    final raw = jsonDecode(text);
    if (raw is! Map ||
        !const [1, 2, 3].contains(raw['schema']) ||
        raw['revision'] is! String ||
        !RegExp(r'^[a-zA-Z0-9._-]{1,80}$').hasMatch(raw['revision']) ||
        raw['routes'] is! List ||
        (raw['routes'] as List).isEmpty ||
        (raw['routes'] as List).length > (raw['schema'] == 1 ? 2 : 4)) {
      throw const FormatException('红果播放规则版本不受支持');
    }
    final names = <String>{};
    for (final route in raw['routes']) {
      if (route is! Map ||
          !(raw['schema'] == 1 ? routeNames.take(2) : routeNames).contains(route['name']) ||
          !names.add(route['name']) ||
          !const ['GET', 'POST'].contains(route['method']) ||
          route['signer'] != 'v5' ||
          !const ['mobile', 'tab'].contains(route['parser'])) {
        throw const FormatException('红果播放规则包含不支持的请求');
      }
      if (raw['schema'] == 3) {
        final providers = route['providers'];
        if (providers is! List ||
            providers.isEmpty ||
            providers.length > upstreamRepositories.length ||
            providers.any((id) => id is! String || !upstreamRepositories.containsKey(id)) ||
            providers.toSet().length != providers.length) {
          throw const FormatException('红果线路缺少有效的七源证据归属');
        }
      }
      final field21 = route['medusaField21'];
      if (field21 != null && (field21 is! int || field21 < 0 || field21 > 65535) ||
          route['medusaProfile'] != null && !const ['legacy', 'device-v1'].contains(route['medusaProfile'])) {
        throw const FormatException('红果签名参数或设备资料配置无效');
      }
      final path = route['path'];
      if (path is! String ||
          !path.startsWith('/') ||
          path.startsWith('//') ||
          path.length > 256 ||
          RegExp(r'[?#\\\r\n]').hasMatch(path)) {
        throw const FormatException('红果播放接口路径无效');
      }
      final origin = route['origin'];
      if (origin != null && origin != '') {
        final uri = origin is String ? Uri.tryParse(origin) : null;
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.userInfo.isNotEmpty ||
            uri.hasPort ||
            uri.path.isNotEmpty ||
            uri.hasQuery ||
            uri.hasFragment ||
            !(uri.host.endsWith('.fqnovel.com') ||
                uri.host.endsWith('.snssdk.com'))) {
          throw const FormatException('红果播放接口域名无效');
        }
      }
      final query = route['query'], keys = <String>{};
      if (query is! List || query.length > 64)
        throw const FormatException('红果播放参数无效');
      for (final pair in query) {
        if (pair is! List ||
            pair.length != 2 ||
            pair.any((v) => v is! String) ||
            (pair[0] as String).isEmpty ||
            (pair[0] as String).length > 64 ||
            (pair[1] as String).length > 512 ||
            !keys.add(pair[0]) ||
            RegExp(r'[&=?\r\n]').hasMatch(pair[0]) ||
            const [
              'klink_egdi',
              'device_id',
              'iid',
              'cdid',
              '_rticket',
              'ts',
            ].contains(pair[0])) {
          throw const FormatException('红果播放参数不可覆盖设备身份');
        }
      }
      final headers = route['headers'];
      if (headers is! Map ||
          headers.entries.any(
            (e) =>
                !const [
                  'user-agent',
                  'accept',
                  'accept-language',
                ].contains('${e.key}'.toLowerCase()) ||
                e.value is! String ||
                (e.value as String).length > 1024 ||
                RegExp(r'[\r\n\x00]').hasMatch(e.value),
          )) {
        throw const FormatException('红果播放请求头无效');
      }
      final body = route['body'] ?? '';
      if (body is! String ||
          body.length > 8192 ||
          route['gzip'] != null && route['gzip'] is! bool ||
          route['method'] == 'GET' &&
              (body.isNotEmpty || route['gzip'] == true)) {
        throw const FormatException('红果播放请求正文无效');
      }
      if (route['method'] == 'POST')
        jsonDecode(body.replaceAll('{episodeId}', '1'));
    }
    if (raw['schema'] == 3) {
      final upstreams = raw['upstreams'];
      if (upstreams is! List ||
          upstreams.length != upstreamRepositories.length) {
        throw const FormatException('红果七源清单不完整');
      }
      final seenUpstreams = <String>{};
      for (final upstream in upstreams) {
        if (upstream is! Map ||
            upstream['id'] is! String ||
            !upstreamRepositories.containsKey(upstream['id']) ||
            !seenUpstreams.add(upstream['id']) ||
            upstream['repository'] != upstreamRepositories[upstream['id']] ||
            upstream['revision'] is! String ||
            !RegExp(r'^[A-Za-z0-9._/-]{1,128}$').hasMatch(upstream['revision']) ||
            !const ['source', 'release-only', 'private-module', 'module-index'].contains(upstream['mode'])) {
          throw const FormatException('红果七源来源记录无效');
        }
      }
    }
    return Map<String, dynamic>.from(raw);
  }

  /// Broken or incomplete updates retain the last validated recipe for this
  /// account/source. An account or hidden-space change selects a different key.
  static Future<Map<String, dynamic>> load(
    String scope,
    String sourceId,
    Future<String?> Function() read,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final key =
        'hongguo_policy_${fingerprint({'scope': scope, 'source': sourceId})}';
    try {
      final text = await read();
      if (text == null) return const {};
      final policy = parse(text);
      await prefs.setString(key, jsonEncode(policy));
      return _current(policy);
    } catch (_) {
      final saved = prefs.getString(key);
      if (saved != null) {
        try {
          return _current(parse(saved));
        } catch (_) {
          /* Rejected cache is never executed. */
        }
      }
      rethrow;
    }
  }
}
