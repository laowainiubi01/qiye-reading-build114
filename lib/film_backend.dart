import 'sorani_account.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart' show rootBundle;
import 'package:xml/xml.dart' as xml;
import 'backend.dart';
import 'privacy_state.dart';
import 'models.dart';
import 'account_tools.dart';
import 'web_bridge.dart';
import 'direct_media.dart';
import 'account_policy.dart';
import 'device_sync.dart';
import 'disk_cache.dart';
import 'library_database.dart';
import 'device_identity.dart';
import 'request_scope.dart';
import 'package:crypto/crypto.dart';
import 'video_script_runtime.dart';
import 'tvbox_envelope.dart';
import 'video_source_import.dart';
import 'source_package.dart';
import 'xbpq_source_adapter.dart';
import 'spider_video_engine.dart';
import 'video_playback_resolver.dart';
import 'guo_module_media.dart';
import 'guo_module_sync.dart';
import 'video_catalog_contract.dart';
import 'hongguo_playback.dart';
import 'hongguo_switch.dart';
import 'hongguo_source_policy.dart';
import 'hongguo_catalog.dart';
import 'source_bank.dart';

dynamic _stableSourceValue(dynamic value) {
  if (value is List) return value.map(_stableSourceValue).toList();
  if (value is Map) {
    final keys = value.keys.map((k) => '$k').toList()..sort();
    return {for (final key in keys) key: _stableSourceValue(value[key])};
  }
  return value;
}

// Accept common JSONC subscription files as data; never evaluate source scripts.
dynamic decodeFilmConfig(String input) {
  var raw = input.trim().replaceFirst(RegExp(r'^\uFEFF'), '');
  if (raw.startsWith('base64://')) raw = utf8.decode(base64.decode(raw.substring(9)));
  if (raw.startsWith('data:application/json;base64,')) {
    raw = utf8.decode(base64.decode(raw.substring('data:application/json;base64,'.length)));
  }
  raw = decodeTvboxEnvelope(raw);
  final clean = StringBuffer();
  var quoted = false, escaped = false;
  for (var i = 0; i < raw.length; i++) {
    final c = raw[i], n = i + 1 < raw.length ? raw[i + 1] : '';
    if (quoted) {
      if (c.codeUnitAt(0) < 32) {
        // A few distributed JSONC subscriptions contain literal newlines in
        // display labels. Escape controls inside strings, preserving the text.
        clean.write('\\u${c.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}');
      } else { clean.write(c); }
      if (escaped) { escaped = false; } else if (c.codeUnitAt(0) == 92) { escaped = true; } else if (c == '"') { quoted = false; }
      continue;
    }
    if (c == '"') { quoted = true; clean.write(c); continue; }
    if (c == '/' && n == '/') {
      while (i < raw.length && raw[i] != '\n') { i++; }
      clean.write('\n'); continue;
    }
    if (c == '/' && n == '*') {
      i += 2;
      while (i + 1 < raw.length && !(raw[i] == '*' && raw[i + 1] == '/')) { i++; }
      if (i + 1 >= raw.length) throw const FormatException('JSON 注释未结束');
      i++; continue;
    }
    clean.write(c);
  }
  final stripped = clean.toString(), output = StringBuffer();
  quoted = false; escaped = false;
  for (var i = 0; i < stripped.length; i++) {
    final c = stripped[i];
    if (quoted) {
      output.write(c);
      if (escaped) { escaped = false; } else if (c.codeUnitAt(0) == 92) { escaped = true; } else if (c == '"') { quoted = false; }
      continue;
    }
    if (c == '"') quoted = true;
    if (c == ',') {
      var j = i + 1;
      while (j < stripped.length && stripped[j].trim().isEmpty) { j++; }
      if (j < stripped.length && (stripped[j] == ']' || stripped[j] == '}')) continue;
    }
    output.write(c);
  }
  return jsonDecode(output.toString());
}

class FilmSource {
  final String name;
  final Uri url;
  final Map<String, String> headers;
  final String webId, status, reason;
  final bool localCopy;
  final Map<String, dynamic> script;
  final List<dynamic> parsers;
  final bool t4;
  FilmSource(this.name, this.url, [this.headers = const {}, this.webId = '',
    this.status = 'ready', this.reason = '', this.localCopy = true, this.script = const {},
    this.parsers = const [], this.t4 = false]);
  String get localSelectionId => 'local:${sha256.convert(utf8.encode(url.toString()))}';
  String get selectionId => webId.isNotEmpty ? 'web:$webId' : localSelectionId;
  bool get isScript => script.isNotEmpty;
  bool get isBaofengCms => !isScript && !t4 && url.scheme == 'https' && url.userInfo.isEmpty &&
    const {'https://bfzyapi.com', 'https://apibfzy.com'}.contains(url.origin) &&
    const {'/api.php/provide/vod', '/api.php/provide/vod/'}.contains(url.path);
  String get displayName => sourceNameWithNetworkHint(name, portableVideoModuleId(script));
  String? get packageRevision {
    final update = script['guoUpdate'];
    if (update is Map && update['digest'] is String) return update['digest'] as String;
    final value = script['sharedPackage'] ?? script['bundle'];
    return value is String ? value : null;
  }
  /// Retain the base selection ID, original ZIP and account grants. Only
  /// the worker and metadata cache use the new package revision.
  FilmSource? get guoProvider {
    final update = script['guoUpdate'];
    if (update is! Map || update['moduleId'] != portableVideoModuleId(script) ||
        update['bundle'] is! String || update['hosts'] is! List ||
        Uri.tryParse('${update['api']}')?.host != sourcePackageHost) return null;
    final active = <String, dynamic>{
      'kind': 'catvod', 'api': update['api'], 'bundle': update['bundle'],
      'baseUrl': update['baseUrl'], 'ext': {
        'moduleId': update['moduleId'], 'baseUrl': update['baseUrl'],
      },
      'guoHosts': update['hosts'], 'guoActive': update['digest'],
      'guoScope': webId.isEmpty ? url.toString() : webId,
    };
    return FilmSource(name, url, const {}, webId, status, reason, localCopy, active, parsers);
  }

  bool get standbyOnly {
    final update = script['guoUpdate'];
    return update is Map && update['standby'] == true &&
        update['moduleId'] == 'hongguo' && FilmBackend.isPackagedHongguo(this);
  }

  bool get isPortableGuoModule {
    final config = script['ext'];
    return protocol == VideoSourceProtocol.catVod && script['bundle'] is String &&
        config is Map && config['moduleId'] is String;
  }
  String get guoVersionLabel {
    final update = script['guoUpdate'], ext = script['ext'];
    if (standbyOnly && update is Map) return '内置优先 · 备用源 ${update['version']}';
    if (update is Map && update['version'] is String) return '真果 ${update['version']} · 已同步';
    if (script['guoVersion'] is String) {
      return '真果 ${script['guoVersion']} · 手动导入${script['guoAdult'] == true ? ' · 限制级' : ''}';
    }
    if (ext is Map && ext['guoVersion'] is String) return '真果 ${ext['guoVersion']} · 后台源';
    return '';
  }

  String get configFingerprint => sha256.convert(utf8.encode(jsonEncode(
    _stableSourceValue({'url': url.toString(), 'headers': headers,
      'script': script, 'parsers': parsers, 't4': t4}),
  ))).toString();
  bool get supportsScriptUpdate => isScript &&
    !['xbpq', 'spider'].contains(script['kind']) && script['bundle'] == null;
  VideoSourceProtocol get protocol => switch (script['kind']) {
    'spider' => VideoSourceProtocol.spider,
    'xbpq' => VideoSourceProtocol.html,
    'drpy' => VideoSourceProtocol.drpy,
    'xptv' => VideoSourceProtocol.xptv,
    _ when isScript => VideoSourceProtocol.catVod,
    _ when !usable => VideoSourceProtocol.unavailable,
    _ when t4 => VideoSourceProtocol.t4,
    _ => VideoSourceProtocol.cms,
  };
  bool get isSpider => protocol == VideoSourceProtocol.spider;
  Uri get requestBase => isScript ? Uri.parse('${script['baseUrl'] ?? script['api']}') : url;
  bool get usable => (isScript || ['http', 'https'].contains(url.scheme) && url.host.isNotEmpty) && status != 'runtime';
  Map<String, String> headersFor(Uri target) => videoHeadersFor(headers, requestBase, target);
  Map<String, dynamic> toJson() => {'name': name, 'url': url.toString(), 'headers': headers,
    'webId': webId, 'status': status, 'reason': reason, 'localCopy': localCopy,
    if (isScript) 'script': script, if (parsers.isNotEmpty) 'parses': parsers, if (t4) 'type': 4};
  static FilmSource? fromJson(dynamic input, {Uri? base, bool fromWeb = false}) {
    if (input is! Map) return null;
    final webId = '${fromWeb ? input['id'] ?? '' : input['webId'] ?? ''}';
    final status = '${input['status'] ?? 'ready'}';
    final reason = '${input['reason'] ?? ''}';
    final localCopy = fromWeb ? false : input['localCopy'] != false;
    final value = '${input['api'] ?? input['url'] ?? input['baseUrl'] ?? ''}'.trim();
    if (value.isEmpty && webId.isNotEmpty && status == 'runtime') {
      return FilmSource('${input['name'] ?? '待配置影视源'}', Uri(), const {}, webId, status, reason, localCopy);
    }
    final parsers = (input['parses'] is List ? input['parses'] as List : const [])
      .whereType<Map>().take(20).map((row) {
        final raw = '${row['url'] ?? ''}'.trim();
        if (raw.isEmpty) return null;
        final uri = (base ?? Uri()).resolve(raw.replaceAll('{url}', '__QIYE_PARSER_URL__'));
        return videoHttpUri(uri) ? {...row, 'url': '$uri'.replaceAll('__QIYE_PARSER_URL__', '{url}')} : null;
      }).whereType<Map>().toList();
    final t4 = '${input['type']}' == '4';
    Map<String, dynamic>? script;
    if (input['script'] is Map) {
      script = Map<String, dynamic>.from(input['script']);
      final api = Uri.tryParse('${script['api']}');
      if (api == null || !['http', 'https'].contains(api.scheme) || api.host.isEmpty || api.userInfo.isNotEmpty) return null;
    } else if (value == 'csp_XBPQ' && (input['ext'] is Map || input['ext'] is String)) {
      final ext = input['ext'];
      final decoded = ext is String && ext.trimLeft().startsWith('{') ? decodeFilmConfig(ext) : ext;
      final api = decoded is Map ? xbpqHome(Map<String, dynamic>.from(decoded), base ?? Uri()) :
        (base ?? Uri()).resolve('$decoded');
      script = {'api': '$api', 'ext': decoded is Map ? decoded : '$api',
        'key': '${input['key'] ?? ''}', 'kind': 'xbpq'};
    } else if (value == 'csp_TvBox' && input['ext'] is String &&
        RegExp(r'\.js(?:[?#]|$)', caseSensitive: false).hasMatch(input['ext'] as String)) {
      final api = (base ?? Uri()).resolve(input['ext'] as String);
      script = {'api': '$api', 'ext': input['config'] ?? '', 'key': '${input['key'] ?? ''}', 'kind': 'xptv'};
    } else if (RegExp(r'\.js(?:\.md5)?(?:[?#]|$)', caseSensitive: false).hasMatch(value)) {
      final rawApi = (base ?? Uri()).resolve(value);
      final api = rawApi.replace(path: rawApi.path.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), ''));
      final engine = input['scriptKind'] ??
        (RegExp(r'dr[_-]?py', caseSensitive: false).hasMatch(api.path) ? 'drpy' : 'catvod');
      final config = input['config'];
      dynamic ext = input['ext'] ?? (engine == 'catvod' && config is Map ? config : '');
      if (ext is String && RegExp(r'^(?:https?://|\.{0,2}/)').hasMatch(ext.trim())) ext = (base ?? api).resolve(ext).toString();
      final modules = input['modules'];
      final site = (base ?? api).resolve('${input['baseUrl'] ?? ''}');
      if (engine == 'drpy' && ext is String && RegExp(r'^[^\s<>{};]+\.js(?:[?#]|$)').hasMatch(ext)) {
        ext = (base ?? api).resolve(ext).toString();
      }
      script = {'api': '$api', 'ext': ext, 'key': '${input['key'] ?? ''}',
        'kind': engine,
        if (input['baseUrl'] is String && videoHttpUri(site)) 'baseUrl': '$site',
        if (modules is Map) 'modules': {
          for (final entry in modules.entries.take(48))
            if (entry.value is String) '${entry.key}': (base ?? api).resolve(entry.value as String).toString(),
        },
        if (rawApi.path.toLowerCase().endsWith('.md5')) 'checksum': '$rawApi'};
    } else if (value.startsWith('csp_')) {
      script = spiderDescriptor(input, base);
      if (script == null) return null;
    } else if (value.isEmpty || '${input['type']}' == '3' ||
        RegExp(r'\.(?:jar|py)(?:\.md5)?(?:[?#]|$)', caseSensitive: false).hasMatch(value)) return null;
    if (script != null) {
      if (input['bundle'] is String && script['kind'] != 'spider') script['bundle'] = input['bundle'];
      script = Map<String, dynamic>.from(_stableSourceValue(script));
      if (retiredPackagedSource(script)) return null;
      final api = Uri.parse('${script['api']}');
      if (!['http', 'https'].contains(api.scheme) || api.host.isEmpty || api.userInfo.isNotEmpty) return null;
      if (api.host == sourcePackageHost && script['bundle'] is! String) return null;
      final identityData = Map<String, dynamic>.of(script)
        ..remove('bundle')..remove('modules')..remove('baseUrl')..remove('sharedPackage')..remove('guoUpdate')
        ..remove('guoHosts')..remove('guoVersion')..remove('guoAdult');
      final identityExt = identityData['ext'];
      if (api.host == sourcePackageHost && api.pathSegments.lastOrNull == 'hongguo.js' && identityExt is Map) {
        identityData['ext'] = {...identityExt}..remove('playbackPolicy');
      }
      final identity = Uri.parse('qiye-js://${sha256.convert(utf8.encode(jsonEncode(identityData)))}');
      dynamic raw = input['headers'] ?? input['header'];
      if (raw is String) { try { raw = jsonDecode(raw); } catch (_) { raw = null; } }
      final headers = <String, String>{};
      if (raw is Map) raw.forEach((k, v) { if (!'$k$v'.contains(RegExp(r'[\r\n]'))) headers['$k'] = '$v'; });
      return FilmSource('${input['name'] ?? input['title'] ?? api.host}', identity, headers, webId,
        status == 'runtime' ? 'ready' : status, status == 'runtime' ? '' : reason, localCopy, script, parsers);
    }
    final uri = (base ?? Uri()).resolve(value);
    if (!['http', 'https'].contains(uri.scheme) || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
    final params = Map<String, String>.of(uri.queryParameters)
      ..remove('ac')..remove('pg')..remove('wd')..remove('t')..remove('ids');
    if ('${input['type']}' == '4' && input['ext'] != null && !params.containsKey('extend')) {
      params['extend'] = input['ext'] is String ? input['ext'] : jsonEncode(input['ext']);
    }
    dynamic rawHeaders = input['headers'] ?? input['header'];
    if (rawHeaders is String) { try { rawHeaders = jsonDecode(rawHeaders); } catch (_) {} }
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      for (final e in rawHeaders.entries) {
        final key = '${e.key}', value = '${e.value}';
        if (!key.contains(RegExp(r'[\r\n]')) && !value.contains(RegExp(r'[\r\n]'))) headers[key] = value;
      }
    }
    return FilmSource('${input['name'] ?? input['title'] ?? uri.host}',
      params.isEmpty ? Uri.parse(uri.toString().split('?').first.split('#').first) : uri.replace(queryParameters: params),
      headers, webId, status, reason, localCopy, const {}, parsers, t4);
  }
}

/// Web entries are authoritative by id. Locally imported sources remain local,
/// including one which also appears in the web registry.
List<FilmSource> mergeWebFilmSources(List<FilmSource> saved, List<Map<String, dynamic>> rows) {
  // Retain local overrides, but keep their web identity while matching the
  // authoritative registry. This also handles a server-side URL change.
  final local = <FilmSource>[];
  for (final source in saved) {
    if (source.webId.isEmpty) {
      local.add(source);
    } else if (source.localCopy && source.usable) {
      local.add(source);
    }
  }
  final result = <FilmSource>[], seen = <String>{};
  for (final row in rows) {
    final incoming = FilmSource.fromJson(row, fromWeb: true);
    if (incoming == null || incoming.webId.isEmpty || !seen.add(incoming.webId)) continue;
    final i = incoming.usable ? local.indexWhere((source) =>
      source.webId.isNotEmpty && source.webId == incoming.webId || source.url == incoming.url) : -1;
    if (i >= 0) {
      final original = local.removeAt(i);
      final packageChanged = incoming.packageRevision != null &&
          original.packageRevision != incoming.packageRevision &&
          (original.script['sharedPackage'] is String || !original.localCopy);
      result.add(FilmSource(
        incoming.name,
        incoming.url,
        original.headers.isNotEmpty ? original.headers : incoming.headers,
        incoming.webId,
        incoming.status,
        incoming.reason,
        original.localCopy,
        packageChanged ? incoming.script : original.script,
        packageChanged ? incoming.parsers : original.parsers,
        packageChanged ? incoming.t4 : original.t4,
      ));
    } else {
      result.add(incoming);
    }
  }
  // If the web registry removed a source, retain an intentional local copy
  // as a standalone local source rather than losing the user's local data.
  return [...result, ...local.map((source) => source.webId.isEmpty
      ? source
      : FilmSource(source.name, source.url, source.headers, '', 'ready', '', true,
          source.script, source.parsers, source.t4))];
}

class FilmEpisode {
  final String title;
  final Uri uri;
  final String token;
  final Uri? playbackBase;
  FilmEpisode(this.title, this.uri, [this.token = '', this.playbackBase]);
}
class FilmLane {
  final String name;
  final List<FilmEpisode> episodes;
  FilmLane(this.name, this.episodes);
}
class FilmMovie {
  final String id, name, cover, intro, remarks;
  final String typeId;
  final List<FilmLane> lanes;
  final List<Uri> coverFallbacks;
  final List<String> titleAliases;
  final String? articleUrl;
  FilmMovie(
    this.id,
    this.name,
    this.cover,
    this.intro,
    this.remarks,
    this.lanes, [
    this.typeId = '',
    this.coverFallbacks = const [],
    this.titleAliases = const [],
    this.articleUrl,
  ]);
  bool matchesIdentity(String requestedId,String requestedName) {
    final title=requestedName.trim();
    if (requestedId.isEmpty || id != requestedId) return false;
    if (title.isEmpty || title == '未命名' || name.trim() == title) return true;
    ({String core, int? year}) presentation(String text) {
      var value = text.replaceAll('：', ':').replaceAll('\u3000', ' ').trim();
      int? year;
      final suffix = RegExp(r'(?:\s+|\s*[（(])((?:19|20)\d{2})[）)]?\s*$').firstMatch(value);
      if (suffix != null) {
        final candidate = int.parse(suffix[1]!);
        final core = value.substring(0, suffix.start).trim();
        if (core.isNotEmpty && candidate <= DateTime.now().year + 1) {
          year = candidate; value = core;
        }
      }
      return (core: value.replaceAll(RegExp(r'\s+'), '').toLowerCase(), year: year);
    }
    final expected = presentation(title);
    return [name, ...titleAliases].map(presentation).any((actual) =>
      expected.core.isNotEmpty && expected.core == actual.core &&
      (expected.year == null || actual.year == null || expected.year == actual.year));
  }
  factory FilmMovie.fromJson(Map<String, dynamic> row, FilmSource source, {Uri? mediaBase}) {
    final base = mediaBase ?? source.requestBase;
    final names = '${row['vod_play_from'] ?? '默认线路'}'.split(r'$$$');
    final groups = '${row['vod_play_url'] ?? ''}'.split(r'$$$');
    final lanes = <FilmLane>[];
    for (var i = 0; i < groups.length; i++) {
      final episodes = <FilmEpisode>[];
      for (final item in groups[i].split('#')) {
        final at = item.indexOf(r'$');
        final raw = (at < 0 ? item : item.substring(at + 1)).trim().replaceFirst(RegExp(r'\|$'), '');
        if (raw.isEmpty) continue;
        final resolved = source.isScript ? null : base.resolve(raw);
        final opaque = resolved == null || source.t4 && !videoHttpUri(resolved);
        final uri = opaque ? Uri(scheme: 'qiye-episode', host: source.url.host, pathSegments: [raw]) : resolved;
        if (opaque || videoHttpUri(uri)) {
          episodes.add(FilmEpisode(at < 0 ? '第${episodes.length + 1}集' : item.substring(0, at).trim(), uri, raw, mediaBase));
        }
      }
      if (episodes.isNotEmpty) lanes.add(FilmLane(i < names.length ? names[i] : '线路 ${i + 1}', episodes));
    }
    if (source.isScript && row['qiye_lanes'] is List) {
      for (final rawLane in (row['qiye_lanes'] as List).whereType<Map>()) {
        final episodes = <FilmEpisode>[];
        final rows = rawLane['episodes'];
        if (rows is! List) continue;
        for (final rawEpisode in rows.whereType<Map>()) {
          final token = '${rawEpisode['token'] ?? ''}';
          if (token.isEmpty || token.length > 32768) continue;
          final uri = Uri(scheme: 'qiye-episode', host: source.url.host, pathSegments: [token]);
          episodes.add(FilmEpisode('${rawEpisode['title'] ?? '正片'}', uri, token));
        }
        if (episodes.isNotEmpty) lanes.add(FilmLane('${rawLane['name'] ?? '默认线路'}', episodes));
      }
    }
    final rawCover = '${row['vod_pic'] ?? row['pic'] ?? ''}'.trim();
    final cover = rawCover.isEmpty
        ? ''
        : base.resolve(rawCover).toString();
    final rawFallbacks = row['vod_pic_backup'] ?? row['vod_pic_fallbacks'];
    final fallbackValues = rawFallbacks is List
        ? rawFallbacks
        : rawFallbacks is String
        ? rawFallbacks.split('||')
        : const <Object?>[];
    final coverFallbacks = <Uri>[];
    for (final value in fallbackValues) {
      final raw = '$value'.trim();
      if (raw.isEmpty) continue;
      final uri = base.resolve(raw);
      if (uri.scheme == 'https' && uri.host.isNotEmpty && uri.userInfo.isEmpty &&
          uri.toString() != cover && !coverFallbacks.contains(uri)) {
        coverFallbacks.add(uri);
      }
    }
    return FilmMovie(
      '${row['vod_id'] ?? row['id'] ?? ''}',
      '${row['vod_name'] ?? row['name'] ?? '未命名'}',
      cover,
      '${row['vod_content'] ?? row['vod_blurb'] ?? ''}',
      '${row['vod_remarks'] ?? row['note'] ?? ''}',
      lanes,
      '${row['type_id'] ?? row['typeId'] ?? row['type_name'] ?? ''}',
      coverFallbacks,
      source.isPortableGuoModule && row['qiye_title_aliases'] is List
          ? (row['qiye_title_aliases'] as List).whereType<String>()
              .where((title) => title.trim().isNotEmpty && title.length <= 512).take(4).toList()
          : const [],
      row['qiye_article_url'] is String ? row['qiye_article_url'] as String : null,
    );
  }
}
class FilmCatalog {
  final List<FilmMovie> movies;
  final Map<String, String> types;
  final int pages;
  final String? searchPageIssue;
  bool get retrySearchPage => searchPageIssue != null;
  FilmCatalog(this.movies, this.types, this.pages, {this.searchPageIssue});
}

class FilmImportReport {
  final List<FilmSource> sources;
  final List<String> unsupported;
  final List<Map<String, dynamic>> liveSources, readingRules;
  FilmImportReport(this.sources, this.unsupported, [this.liveSources = const [], this.readingRules = const []]);
}

class FilmBackend {
  final http.Client client;
  QiyeWebBridge? web;
  final bool localOnly;
  final String sourceSection;
  final RequestScope? requestScope;
  final Map<String, VideoScriptSession> _scriptSessions;
  final bool _ownsScriptSessions;
  Future<bool> _sourceAllowed(FilmSource source) async {
    final policy = await AccountPolicy.current();
    if (!policy.allows(sourceSection)) return false;
    final bank = SourceBank(await Prefs.currentScope());
    if (!await bank.serverManagedAccount()) return true;
    if (sourceSection == 'drama') {
      return (await bank.catalog()).any((row) => row.enabled && row.url == source.webId &&
        row.serverCategories?.contains(MediaKind.drama) == true);
    }
    return (await FilmStore.sources()).any((row) => row.usable &&
      row.webId.isNotEmpty && row.selectionId == source.selectionId);
  }
  FilmBackend({http.Client? client, this.web, this.localOnly = false,
    this.sourceSection = 'film', this.requestScope, Map<String, VideoScriptSession>? scriptSessions})
    : client = client ?? http.Client(), _scriptSessions = scriptSessions ?? {}, _ownsScriptSessions = scriptSessions == null;
  void close({bool closeClient = true}) { if (_ownsScriptSessions) { for (final session in _scriptSessions.values) { session.close(); } _scriptSessions.clear(); } if (closeClient) client.close(); web?.close(); }
  Future<VideoScriptSession> _script(FilmSource source) async {
    final owner = await Prefs.currentScope();
    if (requestScope?.cancelled == true) throw const RequestCancelled();
    final settings = jsonEncode([source.script, _stableSourceValue(source.headers)]);
    final key = '$owner|${source.url}|${sha256.convert(utf8.encode(settings))}';
    if (_scriptSessions[key]?.failed == true) _scriptSessions.remove(key)?.close();
    if (!_scriptSessions.containsKey(key) && _scriptSessions.length >= 4) {
      final idle = _scriptSessions.entries.where((e) => e.value.canEvict).firstOrNull;
      if (idle != null) _scriptSessions.remove(idle.key)?.close();
    }
    return _scriptSessions.putIfAbsent(key, () => VideoScriptSession(source.script, source.headers, owner, scope: _ownsScriptSessions ? requestScope : null));
  }
  Future<bool> updateScript(FilmSource source, {bool rollback = false}) async {
    final owner = await Prefs.currentScope();
    if (!(await AccountPolicy.current()).canManageChildren) throw const FormatException('子账号没有源管理功能');
    if (!source.supportsScriptUpdate) throw const FormatException('仅在线 JS 来源支持规则更新');
    final candidate = VideoScriptSession(source.script, source.headers, owner, refreshRevision: true);
    try {
      final changed = rollback ? await candidate.revisions.rollback() : await candidate.installRevision();
      if (changed) {
        final keys = _scriptSessions.keys.where((key) => key.startsWith('$owner|${source.url}|')).toList();
        for (final key in keys) { _scriptSessions.remove(key)?.close(); }
      }
      return changed;
    } finally { candidate.close(); }
  }

  bool categoryBlocked(FilmSource source, Iterable<String> ids) =>
    accountTools.categoryBlocked(sourceSection, source.webId.isEmpty ? source.url.toString() : source.webId, sourceSection, ids) ||
    accountTools.categoryBlocked(sourceSection, source.url.toString(), sourceSection, ids);

  Future<MediaLink> resolveEpisode(FilmSource source, FilmMovie film, int lane, int index, {bool prepare = false, bool refresh = false}) async {
    if (localOnly) {
    if (!await _sourceAllowed(source)) throw const FormatException('该来源已由后台撤销授权，请同步源列表');
    await accountTools.load(); final id = source.webId.isEmpty ? source.url.toString() : source.webId;
    if (accountTools.sourceBlocked(sourceSection, id) || accountTools.sourceBlocked(sourceSection, source.url.toString()) ||
        categoryBlocked(source, [film.typeId])) {
      throw const FormatException('该来源或分类已屏蔽');
    }
    }
    if(refresh){
      final latest=await browse(source, VideoCatalogRequest.detail(film.id));
      final films=latest.movies.where((m)=>m.matchesIdentity(film.id,film.name)).toList();
      if(films.length!=1)throw const FormatException('刷新后未找到同一影片');
      final lanes=films.single.lanes.where((l)=>l.name==film.lanes[lane].name).toList();
      if(lanes.length!=1)throw const FormatException('刷新后未找到同一播放线路');
      final episodes=lanes.single.episodes.where((e)=>e.title==film.lanes[lane].episodes[index].title).toList();
      if(episodes.length!=1)throw const FormatException('刷新后未找到同一集，请重新打开选集');
      final freshLane=films.single.lanes.indexOf(lanes.single),freshIndex=lanes.single.episodes.indexOf(episodes.single);
      return _resolveEpisodeLink(source,films.single,freshLane,freshIndex,prepare:prepare,fresh:true);
    }
    return _resolveEpisodeLink(source,film,lane,index,prepare:prepare);
  }
  Future<Map<String, dynamic>> hongguoPlaybackPolicy(FilmSource source) async {
    final owner = await Prefs.currentScope();
    final policy = await HongguoSourcePolicy.load(owner, source.webId.isEmpty ? '${source.url}' : source.webId, () async {
      var latest = source;
      // Playback pages may retain their old descriptor after background sync.
      // Resolve the stable source ID again for every episode/retry.
      if (source.webId.startsWith('qiye-drama:')) {
        final rows = await SourceBank(owner).catalog();
        final row = rows.where((r) => r.url == source.webId).firstOrNull;
        if (row != null) latest = FilmSource.fromJson(row.raw['videoSource']) ?? source;
      } else if (source.webId.isNotEmpty) {
        final rows = await FilmStore.sources(scope: owner);
        latest = rows.where((r) => r.webId == source.webId).firstOrNull ?? source;
      }
      if (!isPackagedHongguo(latest)) throw const FormatException('红果源身份已变化，请重新打开作品');
      final ext = latest.script['ext'];
      final config = ext is Map ? ext['playbackPolicy'] : null;
      if (config == null) return null; // Old packages use the corrected built-in profile.
      if (config is Map) return jsonEncode(config);
      if (config is! String || config.contains('..') || config.startsWith('/') ||
          !RegExp(r'^[a-zA-Z0-9_./-]+\.json$').hasMatch(config)) {
        throw const FormatException('红果播放规则文件无效');
      }
      final files = await readSourcePackage(owner, latest.script['bundle'] as String);
      final api = Uri.parse('${latest.script['api']}');
      final text = files[api.resolve(config).toString()];
      if (text == null) throw const FormatException('红果源缺少播放规则文件');
      return text;
    });
    final resolved = policy.isNotEmpty ? policy : HongguoSourcePolicy.parse(
      await rootBundle.loadString('source-extensions/guoapp-all-available-v1.2.0/hongguo-playback.json'),
    );
    if (owner != await Prefs.currentScope()) throw const RequestCancelled();
    return resolved;
  }
  // This cache lives only as long as the account's playback script sessions.
  // Keys include the precise module revision. Never share media or credentials.
  static final _standbySessions = Expando<HongguoStandbyCache<FilmCatalog>>();

  Future<OfficialVideoEpisode> _official(FilmSource source, FilmMovie film,
      FilmEpisode episode, Uri uri) async {
    final owner = await Prefs.currentScope();
    final policy = await hongguoPlaybackPolicy(source);
    final plan = HongguoSwitchPlan.parse(film.id, episode.token, uri);
    if (!localOnly || sourceSection != 'drama' || source.webId.isEmpty ||
        !isPackagedHongguo(source) || plan == null) {
      return OfficialVideoEpisode(uri, null, policy);
    }
    if (owner != await Prefs.currentScope()) throw const RequestCancelled();
    final bank = SourceBank(owner);
    final cache = _standbySessions[_scriptSessions] ??= HongguoStandbyCache<FilmCatalog>();
    if (source.standbyOnly && source.guoProvider != null) plan.revision = source.packageRevision;

    // The page (or its preloaded link) can predate the foreground sync.
    // Look up the exact enabled rule again only when a fallback is needed.
    Future<({SourceRule rule, FilmSource source})> current(bool Function() cancelled) async {
      if (cancelled() || requestScope?.cancelled == true || owner != await Prefs.currentScope()) {
        throw const RequestCancelled();
      }
      final rows = await bank.catalog();
      final rule = rows.where((r) => r.url == source.webId && r.enabled).firstOrNull;
      final video = rule?.raw['videoSource'];
      final latest = video is Map ? FilmSource.fromJson({...video, 'webId':source.webId}) : null;
      if (rule == null || latest == null || latest.url != source.url ||
          rule.raw['channelScope'] != 'drama' || !isPackagedHongguo(latest) ||
          !await _sourceAllowed(latest)) throw const RequestCancelled();
      await accountTools.load();
      if (cancelled() || owner != await Prefs.currentScope() ||
          accountTools.sourceBlocked(sourceSection, latest.webId) ||
          accountTools.sourceBlocked(sourceSection, latest.url.toString()) ||
          categoryBlocked(latest, [film.typeId])) throw const RequestCancelled();
      return (rule:rule, source:latest);
    }

    return HongguoStandbyEpisode(uri, policy, (cancelled) async {
      if (!plan.ready) throw const FormatException('无法确认红果分集');
      plan.stage = 'checkingSource';
      var selected = await current(cancelled);
      final repairKey = jsonEncode([owner, source.webId, 'repair']);
      if (!selected.source.standbyOnly && selected.source.script['guoUpdate'] == null) {
        plan.revision = null;
        if (cache.cooling(repairKey)) {
          plan.stage = 'syncBackoff';
          throw const FormatException('备用模块暂未同步');
        }
        plan.stage = 'connecting';
        final web = PrivacySpace.isPrivate(owner)
            ? await QiyeWebStore.privateSources() : await QiyeWebStore.current();
        try {
          if (web == null) throw const FormatException('账号服务器未连接');
          await GuoModuleSync.repairStandby(web, bank, selected.rule, cancelled,
              (stage) { if (!cancelled()) plan.stage = stage; });
        } finally {
          web?.close();
        }
        selected = await current(cancelled);
        if (!selected.source.standbyOnly && !cancelled()) cache.backoff(repairKey);
      }
      final base = selected.source;
      final provider = base.standbyOnly ? base.guoProvider : null;
      if (provider == null) throw const FormatException('备用模块不可用');
      final digest = base.packageRevision!;
      plan.revision = digest;
      final key = jsonEncode([owner, source.webId, digest, film.id]);
      Future<void> verify() async {
        final active = (await current(cancelled)).source;
        if (!active.standbyOnly || active.packageRevision != digest) throw const RequestCancelled();
      }
      if (cache.cooling(key)) {
        plan.stage = 'directoryBackoff';
        throw const FormatException('备用源稍后再试');
      }
      try {
        plan.stage = 'directory';
        final catalog = await cache.load(key, () => browse(provider, VideoCatalogRequest.detail(film.id)));
        if (cancelled()) throw const RequestCancelled();
        plan.stage = 'seriesMatch';
        final row = catalog.movies.singleWhere((m) => m.matchesIdentity(film.id, film.name));
        plan.stage = 'episodeMatch';
        final matches = <(int, int)>[];
        for (var i = 0; i < row.lanes.length; i++) {
          final entries = row.lanes[i].episodes;
          for (var j = 0; j < entries.length; j++) {
            if (sameHongguoEpisode(film.id, plan.token, entries[j].token, digest)) {
              matches.add((i, j));
            }
          }
        }
        if (matches.length != 1) throw const FormatException('备用源分集不匹配');
        await verify();
        plan.stage = 'media';
        final episodePage = HongguoPlayback.danmakuUri(film.id, plan.videoId);
        if (episodePage == null) throw const FormatException('备用源分集不匹配');
        final media = await _resolveEpisodeLink(base, row, matches.single.$1,
            matches.single.$2, prepare: false,
            standbyFile: (data, url) => HongguoPlayback.standbyFile(
              episodePage, data, url, verify: verify,
            ));
        await verify();
        plan.stage = 'mediaCheck';
        if (media.uri.scheme != 'https' &&
            !(media.uri.scheme == 'http' && media.uri.host == '127.0.0.1')) {
          throw const FormatException('备用线路地址无效');
        }
        if (media.expiresAt?.isBefore(DateTime.now().add(const Duration(seconds: 5))) == true) {
          throw const FormatException('备用线路已过期');
        }
        plan.stage = media is HongguoStandbyFile ? 'fileReady' : 'resolved';
        return media;
      } on RequestCancelled {
        if (!cancelled()) plan.stage = 'sourceChanged';
        rethrow;
      } catch (error) {
        if (!cancelled()) {
          if (error is HongguoPlaybackFailure) {
            plan.stage = error.code;
          } else if (error is FormatException && error.message.contains('未支持的媒体加密方式')) {
            plan.stage = 'unsupportedFormat';
          }
          if (const {'directory','seriesMatch','media'}.contains(plan.stage)) cache.backoff(key);
        }
        rethrow;
      }
    }, plan.revision, plan: plan);
  }

  Future<MediaLink> _resolveEpisodeLink(FilmSource source, FilmMovie film, int lane, int index, {bool prepare=false,bool fresh=false,GuoSingleFileHandler? standbyFile}) async {
    final episode = film.lanes[lane].episodes[index], flag = film.lanes[lane].name;
    // An open page may contain episodes from the base source. Never send
    // a native episode token to a replacement JS module, or vice versa.
    final provider = source.guoProvider;
    final allowFile = source.standbyOnly && sourceSection == 'drama' && localOnly;
    if (episode.token.startsWith('{')) {
      dynamic token;
      try { token = jsonDecode(episode.token); } on FormatException { /* Native token. */ }
      if (token is Map && token['qiyeGuo'] is String) {
        if (provider == null || token['qiyeGuo'] != provider.script['guoActive']) {
          throw const FormatException('来源已更新，请重新打开作品以刷新剧集');
        }
        source = provider;
      }
    }
    final playback = VideoPlaybackResolver(client, scope: requestScope);
    Future<MediaLink> resolve(dynamic result, {bool inspect = false,
        Future<Map<String, String>> Function(Uri)? sessionHeaders,
        GuoMediaKeyLoader? moduleKeyLoader}) =>
      playback.resolve(result, base: episode.playbackBase ?? source.requestBase, flag: flag,
        parsers: source.parsers, headersFor: source.headersFor,
        sessionHeaders: sessionHeaders, moduleKeyLoader: moduleKeyLoader, inspect: inspect,
        moduleSingleFile: allowFile && provider != null && identical(source, provider)
            ? standbyFile : null);
    if (source.isScript) {
      if (HongguoPlayback.supported && isPackagedHongguo(source)) {
        final official = HongguoPlayback.nativePlaybackPage(film.id, episode.token);
        if (official != null) throw await _official(source, film, episode, official);
      }
      if (localOnly && sourceSection == 'drama' && source.webId.isNotEmpty &&
          portableVideoModuleId(source.script)=='sorani') {
        // Trust only the series and chapter pairing. The module cannot
        // choose where the authenticated request is sent.
        final task = jsonDecode(episode.token);
        final id = task is Map ? SoraniAccount.episodeId(film.id,task) : null;
        if (id != null) {
          final owner=await Prefs.currentScope();
          if (task['soraniManaged']==true) {
            final row=await _soraniRemote(source,film.id,episode:id);
            if(row==null)throw const FormatException('请在栖页刷新青空目录');
            return SoraniAccount.mediaFrom(row);
          }
          final account=SoraniAccount(owner,source.webId,() async =>
            requestScope?.cancelled!=true && owner==await Prefs.currentScope() &&
            await _sourceAllowed(source));
          return account.play(id);
        }
      }
      final engine = await _engine(source);
      final result = await engine.call('play', [
        flag, episode.token.isEmpty ? episode.uri.toString() : episode.token,
        film.lanes.map((l) => l.name).toList(),
      ]);
      final MediaLink media;
      try {
        media = await resolve(result, sessionHeaders: engine.mediaHeaders,
          moduleKeyLoader: !source.isPortableGuoModule ? null : (uri,referer) async {
            if (localOnly && !await _sourceAllowed(source)) throw const FormatException('该来源已由后台撤销授权');
            final value = await (await _engine(source)).call('mediaKey', ['$uri',referer]);
            if (value is! String || value.length != 24) throw const FormatException('源站未返回有效播放密钥');
            return base64Decode(value);
          });
      } on OfficialVideoEpisode catch (official) {
        if (!HongguoPlayback.supported || !isPackagedHongguo(source)) rethrow;
        throw await _official(source, film, episode, official.url);
      }
      if (!isPackagedHongguo(source) || episode.token.isEmpty) return media;
      final Map<dynamic, dynamic> token;
      try {
        final value = jsonDecode(episode.token);
        if (value is! Map) return media;
        token = value;
      } on FormatException { return media; }
      if (token['seriesId'] != film.id || token['videoId'] is! String) return media;
      final danmaku = HongguoPlayback.danmakuUri(film.id, token['videoId'] as String);
      return MediaLink(media.uri, media.headers, format: media.format, expiresAt: media.expiresAt,
        primeNativeFirstFrame: media.primeNativeFirstFrame, danmakuEpisode: danmaku);
    }
    final uri = episode.uri;
    if (!directMediaUri(uri, MediaKind.drama)) {
      if (source.t4) {
        try {
          final api = source.url.replace(queryParameters: {...source.url.queryParameters,
            'play': episode.token.isEmpty ? '$uri' : episode.token, 'flag': flag});
          final result = await readVideoJson(client, api, scope: requestScope, headers: source.headers);
          final normalized = VideoPlaybackResolver.result(result);
          if (normalized['url'] != null) return await resolve(normalized);
        } on RequestCancelled { rethrow; }
        on VideoSourceFailure catch (error) {
          if (uri.scheme == 'qiye-episode' || error.kind == VideoSourceFailureKind.access) rethrow;
        } on Exception { /* Some T4 endpoints only provide a CMS catalogue. */ }
      }
      if (uri.scheme == 'qiye-episode') throw const FormatException('T4 未返回剧集的可播放地址');
      if (localOnly) return resolve({'url': '$uri', 'parse': source.parsers.isNotEmpty}, inspect: true);
      if (source.webId.isNotEmpty && web != null) {
        final result = await web!.request('film/play', body: {'sourceId': source.webId, 'id': film.id,
          'line': lane, 'index': index, 'mode': 'direct', 'prepare': prepare, 'fresh': fresh});
        return resolve(result);
      }
    }
    final raw = episode.token.isNotEmpty ? episode.token : '$uri';
    if (source.isBaofengCms && flag.trim().toLowerCase() == 'bfzym3u8' && directMediaUri(uri, MediaKind.drama)) {
      final link = parseMediaLink(raw, base: episode.playbackBase ?? source.requestBase);
      final host = link.uri.host;
      // The source moved this media domain on 2026-11-20. Keep the full path and signature.
      if (videoHttpUri(link.uri) && (host == 'fengbao12.com' || host.endsWith('.fengbao12.com'))) {
        final migrated = link.uri.replace(host: '${host.substring(0, host.length - 'fengbao12.com'.length)}baofeng12.com');
        return resolve({'url': '$migrated', 'headers': videoHeadersFor(link.headers, link.uri, migrated)});
      }
    }
    return resolve(raw);
  }

  Future<({
    Future<dynamic> Function(String, List<dynamic>) call,
    Future<Map<String, String>> Function(Uri)? mediaHeaders,
  })> _engine(FilmSource source) async {
    final owner = await Prefs.currentScope();
    if (source.isSpider) {
      final session = sha256.convert(utf8.encode('$owner|${source.url}')).toString();
      final engine = SpiderVideoEngine(client, source.script, scope: requestScope);
      return (call: (method, args) => engine.call(method, args, session: session), mediaHeaders: null);
    }
    if (source.protocol == VideoSourceProtocol.html) {
      final engine = XbpqSourceAdapter(source, client, owner, scope: requestScope);
      return (call: engine.call, mediaHeaders: null);
    }
    final session = await _script(source);
    return (call: session.call, mediaHeaders: (uri) async =>
      Map<String, String>.from(await session.call('__headers', ['$uri'])));
  }

  Future<List<FilmSource>> parseImport(String input) async => (await parseImportReport(input)).sources;
  Future<FilmImportReport> parseImportReport(String input, {String? filePath, String? owner}) {
    final importer = VideoSourceImporter(client, requestScope, owner: owner);
    return filePath == null ? importer.parse(input) : importer.parseFile(filePath);
  }

  Future<FilmCatalog> catalog(FilmSource source, {String query = '', String type = '', int page = 1, String id = ''}) =>
    browse(source, id.isNotEmpty ? VideoCatalogRequest.detail(id, page: page, category: type, query: query) :
      query.isNotEmpty ? VideoCatalogRequest.search(query, page, type) :
      type.isNotEmpty ? VideoCatalogRequest.category(type, page) : VideoCatalogRequest.recommendations(page));

  String _metadataKey(FilmSource source, VideoCatalogRequest request, String owner) =>
      cacheKey([owner,sourceSection,source.selectionId,source.packageRevision,
        source.url.toString(),request.operation.name,request.value,request.page,
        request.category,request.query,
        if (isPackagedHongguo(source) &&
            (request.operation == VideoCatalogOperation.category ||
             request.operation == VideoCatalogOperation.recommendations)) 'hongguo-catalog-v2']);

  CacheBucket _metadataBucket(VideoCatalogRequest request) => switch(request.operation) {
    VideoCatalogOperation.detail => CacheBucket.detail,
    VideoCatalogOperation.search => CacheBucket.search,
    _ => CacheBucket.category,
  };

  Future<FilmCatalog?> cachedCatalog(FilmSource source,VideoCatalogRequest request,String owner) async {
    final policy=await AccountPolicy.current();
    final blocked=policy.blocked(sourceSection=='film'?'film':'book',
        source.webId.isEmpty?source.url.toString():source.webId,sourceSection);
    if (!await _sourceAllowed(source) || !policy.allows(sourceSection) || privateCacheHeaders(source.headers) ||
        accountTools.sourceBlocked(sourceSection,source.selectionId) ||
        accountTools.sourceBlocked(sourceSection,source.webId.isEmpty?source.url.toString():source.webId) ||
        blocked.contains(request.category) || categoryBlocked(source,[request.category])) return null;
    final data=await QiyeDiskCache.instance.readJson(_metadataBucket(request),_metadataKey(source,request,owner));
    if (data==null || owner!=await Prefs.currentScope()) return null;
    final types=Map<String,String>.from(data['types'] as Map? ?? {})
      ..removeWhere((id,name)=>blocked.contains(id)||blocked.contains(name)||categoryBlocked(source,[id,name]));
    final movies=unpackList(data['movies']).map((row)=>FilmMovie(
      '${row['id']}','${row['name']}','${row['cover']}','${row['intro']}','${row['remarks']}',[],
      '${row['typeId']}',
      (row['coverFallbacks'] is List
          ? (row['coverFallbacks'] as List).map((value) => Uri.tryParse('$value')).whereType<Uri>().toList()
          : const <Uri>[]),
      const [],
      row['articleUrl'] is String ? row['articleUrl'] as String : null,
    )).where((movie)=>movie.id.isNotEmpty && !blocked.contains(movie.typeId) &&
        !(movie.typeId.isEmpty&&blocked.contains('__unclassified__')) && !categoryBlocked(source,[movie.typeId]) &&
        (request.id.isEmpty || movie.id==request.id)).toList();
    return FilmCatalog(movies,types,(data['pages'] as num?)?.toInt() ?? 1);
  }

  Future<void> rememberCatalog(FilmSource source,VideoCatalogRequest request,String owner,FilmCatalog result) async {
    if (privateCacheHeaders(source.headers) || result.retrySearchPage || owner!=await Prefs.currentScope()) return;
    final movies=[
      for (final movie in result.movies.take(240))
        if (movie.id.isNotEmpty && safeCacheAddress(movie.id) && (request.id.isEmpty || movie.id==request.id))
          {'id':movie.id,'name':movie.name,'cover':safeCacheAddress(movie.cover)?movie.cover:'',
           'coverFallbacks':movie.coverFallbacks.where((uri)=>safeCacheAddress(uri.toString())).map((uri)=>uri.toString()).toList(),
           'intro':movie.intro.length>4000?movie.intro.substring(0,4000):movie.intro,
           'remarks':movie.remarks,'typeId':movie.typeId,
           if (movie.articleUrl case final String url when safeCacheAddress(url))
             'articleUrl':url},
    ];
    if (request.id.isNotEmpty && movies.length!=1) return;
    await QiyeDiskCache.instance.writeJson(_metadataBucket(request),_metadataKey(source,request,owner),{
      'movies':movies,'types':result.types,'pages':result.pages,
    });
  }

  Future<FilmCatalog> browse(FilmSource source, VideoCatalogRequest request) async {
    final categories = request.operation == VideoCatalogOperation.categories;
    if (localOnly) {
      if (!await _sourceAllowed(source)) throw const FormatException('该来源已由后台撤销授权，请同步源列表');
      await accountTools.load();
      final sourceId = source.webId.isEmpty ? source.url.toString() : source.webId;
      if (accountTools.sourceBlocked(sourceSection, sourceId) ||
          accountTools.sourceBlocked(sourceSection, source.url.toString())) {
        if (categories) return FilmCatalog([], {}, 1);
        throw const FormatException('该影视源已屏蔽');
      }
      if (request.category.isNotEmpty && categoryBlocked(source, [request.category])) {
        return FilmCatalog([], {}, 1);
      }
    }
    final result = categories ? FilmCatalog([], await _readCategories(source), 1)
      : await _readCatalog(source, request);
    if (!localOnly) return result;
    final types = Map<String, String>.of(result.types)
      ..removeWhere((key, name) => categoryBlocked(source, [key, name]));
    final movies = result.movies.where((movie) => !categoryBlocked(source, [movie.typeId])).toList();
    return FilmCatalog(movies, types, result.pages, searchPageIssue: result.searchPageIssue);
  }

  Future<FilmCatalog> _readCatalog(FilmSource source, VideoCatalogRequest request) async {
    if (!source.usable) throw FormatException(source.reason.isNotEmpty ? source.reason : '该影视源需要运行引擎');
    try { return await _directCatalog(source, request); }
    on RequestCancelled { rethrow; }
    catch (directError) {
      if (source.isScript || localOnly || web == null || source.webId.isEmpty) rethrow;
      try {
        return await _webCatalog(source, query: request.query, type: request.category,
          page: request.page, id: request.id);
      } on RequestCancelled { rethrow; }
      catch (_) { throw FormatException('影视源读取失败：$directError'); }
    }
  }
  Future<Map<String, String>> categories(FilmSource source) async =>
    (await browse(source, const VideoCatalogRequest.categories())).types;
  Future<Map<String, String>> categoriesForManagement(FilmSource source) async {
    if (!(await AccountPolicy.current()).canManageChildren) throw const FormatException('子账号没有源管理功能');
    if (localOnly && !await _sourceAllowed(source)) throw const FormatException('该来源已由后台撤销授权');
    return _readCategories(source);
  }
  Future<Map<String, String>> _readCategories(FilmSource source) async {
    if (!source.usable) throw FormatException(source.reason.isNotEmpty ? source.reason : '该影视源需要运行引擎');
    const request = VideoCatalogRequest.categories();
    Object? failure;
    try {
      final result = await _directCatalog(source, request);
      if (source.isScript || result.types.isNotEmpty) return result.types;
    } on RequestCancelled { rethrow; }
    on VideoSourceFailure catch (error) {
      if (error.kind == VideoSourceFailureKind.access) rethrow;
      failure = error;
    } catch (error) { failure = error; }
    if (source.t4) {
      final uri = source.url.replace(queryParameters: {...source.url.queryParameters, 'filter': 'true'});
      final raw = await readVideoJson(client, uri, scope: requestScope, headers: source.headers);
      return (await _mapCatalog(source, decodeVideoCatalog(raw, request, engine: false), 1)).types;
    }
    if (!localOnly && web != null && source.webId.isNotEmpty) return (await _webCatalog(source)).types;
    if (failure != null) throw failure;
    return {};
  }
  Future<FilmCatalog> _webCatalog(FilmSource source, {String query = '', String type = '', int page = 1, String id = ''}) async {
    if (id.isNotEmpty) {
      final result = await web!.request('film/detail', query: {'source': source.webId, 'id': id});
      final book = result['book'];
      if (book is! Map) throw const FormatException('网页未返回影片详情');
      final lanes = <FilmLane>[];
      for (final row in (result['lanes'] is List ? result['lanes'] as List : []).whereType<Map>()) {
        final episodes = <FilmEpisode>[];
        for (final item in (row['episodes'] is List ? row['episodes'] as List : []).whereType<Map>()) {
          final uri = Uri.tryParse('${item['url'] ?? ''}');
          if (uri != null && ['http', 'https'].contains(uri.scheme)) episodes.add(FilmEpisode('${item['title'] ?? '正片'}', uri));
        }
        if (episodes.isNotEmpty) lanes.add(FilmLane('${row['name'] ?? '默认线路'}', episodes));
      }
      return FilmCatalog([FilmMovie('${book['id'] ?? ''}', '${book['name'] ?? '未命名'}',
        '${book['coverUrl'] ?? ''}', '${book['intro'] ?? ''}', '${book['remarks'] ?? ''}', lanes)], {}, 1);
    }
    final result = await web!.request('film/catalog', query: {'source': source.webId,
      'key': query, 'type': type, 'page': '$page'});
    final rows = (result['items'] is List ? result['items'] as List : []).whereType<Map>();
    final movies = rows.map((e) => FilmMovie('${e['id'] ?? ''}', '${e['name'] ?? '未命名'}',
      '${e['coverUrl'] ?? ''}', '${e['intro'] ?? ''}', '${e['remarks'] ?? ''}', [])).toList();
    final types = <String, String>{};
    for (final item in (result['classes'] is List ? result['classes'] as List : []).whereType<Map>()) {
      types['${item['id']}'] = '${item['name']}';
    }
    return FilmCatalog(movies, types, (result['pages'] as num?)?.toInt() ?? 1);
  }
  Future<FilmCatalog> _directCatalog(FilmSource source, VideoCatalogRequest request) async {
    if (source.isScript) return _engineCatalog(source, request);
    final uri = source.url.replace(queryParameters: {...source.url.queryParameters,
      'ac': request.action, if (request.query.isNotEmpty) 'wd': request.query,
      if (request.category.isNotEmpty) 't': request.category,
      if (request.id.isNotEmpty) 'ids': request.id, 'pg': '${request.page}'});
    final configured = source.url;
    if (source.isBaofengCms && configured.host == 'bfzyapi.com' && !configured.hasQuery && !configured.hasFragment) {
      // The provider publishes apibfzy.com as primary and this older host as backup.
      final primary = uri.replace(host: 'apibfzy.com', path: '/api.php/provide/vod/');
      try {
        final result = await _httpCatalog(source, request, primary);
        if (request.operation != VideoCatalogOperation.categories || result.types.isNotEmpty) return result;
      } on RequestCancelled { rethrow; }
      catch (_) { /* Allow the configured backup to handle failures on the primary. */ }
    }
    return _httpCatalog(source, request, uri);
  }
  Future<FilmCatalog> _httpCatalog(FilmSource source, VideoCatalogRequest request, Uri uri) async {
    if (requestScope?.cancelled == true) throw const RequestCancelled();
    final isOriginalOrigin = uri.origin == source.url.origin;
    final headers = isOriginalOrigin ? source.headers : source.headersFor(uri);
    final http.Response response;
    try {
      response = await (() async {
        if (requestScope == null) return client.get(uri, headers: headers);
        return http.Response.fromStream(await client.send(http.AbortableRequest('GET', uri,
          abortTrigger: requestScope!.abortTrigger)..headers.addAll(headers)));
      })().timeout(const Duration(seconds: 25));
    } on http.RequestAbortedException { throw const RequestCancelled(); }
    if (requestScope?.cancelled == true) throw const RequestCancelled();
    if (response.statusCode >= 400) throw VideoSourceFailure.http(response.statusCode);
    if (response.bodyBytes.length > 4 * 1024 * 1024) throw const FormatException('影视源返回内容过大');
    final text = utf8.decode(response.bodyBytes, allowMalformed: true).trim();
    final Map<String, dynamic> body;
    if (text.startsWith('<')) {
      if (RegExp(r'<!DOCTYPE|<!ENTITY', caseSensitive: false).hasMatch(text)) throw const FormatException('不支持包含 DTD 的影视 XML');
      final xml.XmlDocument doc;
      try { doc = xml.XmlDocument.parse(text); }
      on xml.XmlParserException {
        throw const VideoSourceFailure.response('影视源未返回有效的 XML');
      }
      final list = doc.findAllElements('list').firstOrNull;
      final classes = doc.findAllElements('ty').toList();
      if (list == null && (request.needsList || classes.isEmpty)) {
        throw const VideoSourceFailure.response('影视源返回的 XML 缺少采集数据');
      }
      final rows = <Map<String, dynamic>>[];
      String child(xml.XmlElement el, String tag) => el.findElements(tag).firstOrNull?.innerText ?? '';
      for (final item in doc.findAllElements('video')) {
        final groups = item.findAllElements('dd').toList();
        rows.add({'vod_id': child(item, 'id'), 'vod_name': child(item, 'name'), 'vod_pic': child(item, 'pic'),
          'type_id': child(item, 'tid'), 'vod_content': child(item, 'des'), 'vod_remarks': child(item, 'note'),
          'vod_play_from': groups.map((e) => e.getAttribute('from') ?? '默认线路').join(r'$$$'),
          'vod_play_url': groups.map((e) => e.innerText).join(r'$$$')});
      }
      body = {'list': rows, 'pagecount': list?.getAttribute('pagecount') ?? '1',
        'class': classes.map((e) => {'type_id': e.getAttribute('id'), 'type_name': e.innerText}).toList()};
    } else {
      final match = RegExp(r'^[\w.$]+\s*\(([\s\S]*)\)\s*;?$').firstMatch(text);
      body = decodeVideoCatalog(match == null ? text : match.group(1)!, request, engine: false);
    }
    return _mapCatalog(source, body, request.page, mediaBase: isOriginalOrigin ? null : uri);
  }

  static bool isPackagedHongguo(FilmSource source) {
    final api = Uri.tryParse('${source.script['api']}');
    final ext = source.script['ext'];
    return source.protocol == VideoSourceProtocol.catVod && source.script['bundle'] is String &&
      api != null && api.scheme == 'https' && api.host == sourcePackageHost &&
      api.pathSegments.lastOrNull == 'hongguo.js' &&
      !source.isPortableGuoModule && ext is Map && ext['baseUrl'] == 'https://hongguoduanju.com';
  }

  // Only site-independent IDs cross this boundary. The Web service resolves
  // the fixed account and never sends a Sorani session back to the device.
  Future<Map?> _soraniRemote(FilmSource source,String film,{String? episode}) async {
    final requiredSession = episode!=null;
    if (!RegExp(r'^qiye-drama:[a-f0-9]{24}$').hasMatch(source.webId)) return null;
    final owner=await Prefs.currentScope();
    final bridge=PrivacySpace.isPrivate(owner)
        ? await QiyeWebStore.privateSources() : await QiyeWebStore.current();
    if (bridge==null) {
      if (requiredSession) throw const FormatException('请重新连接栖页服务器');
      return null;
    }
    try {
      final data=await bridge.request('app/drama/sorani',body:{
        'source':source.webId,'film':film,if(episode!=null)'episode':episode,
      },timeout:const Duration(seconds:22));
      if (owner!=await Prefs.currentScope() || requestScope?.cancelled==true ||
          !await _sourceAllowed(source)) throw const RequestCancelled();
      if (data['managed']!=true) {
        if (requiredSession) throw const FormatException('后台青空会话已变更，请刷新目录');
        return null;
      }
      if (data['film']!=film || (episode!=null && data['episode']!=episode)) {
        throw const FormatException('青空作品或分集不匹配');
      }
      return data;
    } on QiyeWebHttpError catch(e) {
      if (!requiredSession && (e.status==404 || e.status==405)) return null;
      rethrow;
    } finally { bridge.close(); }
  }

  static FilmMovie soraniDirectory(String film,Map data,{required bool managed}) {
    final id='${data['id'] ?? data['videoId'] ?? data['film'] ?? ''}';
    final title='${data['title'] ?? data['name'] ?? data['videoTitle'] ?? ''}'.trim();
    final raw=data['episodes'];
    final numeric=RegExp(r'^\d{1,64}$');
    if(!numeric.hasMatch(film)||id!=film||title.isEmpty||raw is! List||raw.length>10000){
      throw const FormatException('青空作品目录无效或与当前作品不符');
    }
    final seen=<String>{};
    final rows=<(int,String,String)>[];
    for (var i=0;i<raw.length;i++) {
      final row=raw[i];
      if(row is! Map || row['enabled']==false)continue;
      final eid='${row['episodeId']??row['id']??''}';
      if(!numeric.hasMatch(eid)||!seen.add(eid))continue;
      final n=int.tryParse('${row['episodeOrder']??''}')??0;
      final order=n>0?n:i+1;
      final label='${row['episodeLabel']??row['title']??row['displayTitle']??''}'.trim();
      rows.add((order,eid,label.isEmpty?'第 $order 集':label));
    }
    if(rows.isEmpty)throw const FormatException('青空账号没有返回可用分集，请刷新目录');
    rows.sort((a,b)=>a.$1.compareTo(b.$1));
    final episodes=<FilmEpisode>[];
    for (final (order,eid,label) in rows) {
      final token=jsonEncode({'dramaId':'sorani:$film','soraniManaged':managed,
        'chapter':{'id':'sorani:$film:$eid','source':'sorani','currentEpisode':order,
        'videoUrl':'sorani-play://$eid'}});
      episodes.add(FilmEpisode(label,Uri(scheme:'qiye-episode',host:'sorani',
        pathSegments:[film,eid]),token));
    }
    return FilmMovie(film,title,'','','${episodes.length}集',[FilmLane('默认线路',episodes)],
      '${data['categoryId']??data['typeId']??''}');
  }

  Future<FilmCatalog> _engineCatalog(FilmSource source, VideoCatalogRequest request) async {
    if (requestScope?.cancelled == true) throw const RequestCancelled();
    if (request.operation==VideoCatalogOperation.detail && localOnly &&
        sourceSection=='drama' && source.webId.isNotEmpty &&
        portableVideoModuleId(source.script)=='sorani') {
      final owner=await Prefs.currentScope();
      Future<bool> active() async => requestScope?.cancelled!=true &&
          owner==await Prefs.currentScope() && await _sourceAllowed(source);
      if(!await active()) throw const RequestCancelled();
      final remote=await _soraniRemote(source,request.id);
      final local=SoraniAccount(owner,source.webId,active);
      final data=remote??await local.authenticatedDetail(request.id);
      if(data!=null){
        if(!await active())throw const RequestCancelled();
        final movie=soraniDirectory(request.id,data,managed:remote!=null);
        if(categoryBlocked(source,[movie.typeId]))throw const FormatException('该分类已屏蔽');
        return FilmCatalog([movie],{},1);
      }
    }
    final provider = source.guoProvider;
    if (provider != null && source.standbyOnly) {
      // Keep the native search, categories and normal detail path untouched.
      if (request.operation != VideoCatalogOperation.detail) return _baseCatalog(source, request);
      try {
        return await _baseCatalog(source, request);
      } on FormatException catch (error) {
        if (error is VideoSourceFailure && error.kind == VideoSourceFailureKind.access) rethrow;
        if (!RegExp(r'红果详情没有返回有效分集 ID|红果详情暂不可用|红果暂未返回可用分集').hasMatch(error.message) ||
            RegExp(r'401|403|429|授权|登录|付费|会员|限流|VIP', caseSensitive:false).hasMatch(error.message)) rethrow;
        if (localOnly && !await _sourceAllowed(source)) rethrow;
        final view = await _engineCatalog(provider, request).timeout(const Duration(seconds: 4));
        if (!view.movies.any((m) => m.id == request.id && m.lanes.isNotEmpty)) rethrow;
        return view;
      }
    }
    if (provider != null) {
      try {
        final result = await _engineCatalog(provider, request);
        if (request.operation != VideoCatalogOperation.detail ||
            result.movies.any((m) => m.id == request.id && m.lanes.isNotEmpty)) return result;
      } on RequestCancelled { rethrow; }
      on VideoSourceFailure catch (e) {
        if (e.kind == VideoSourceFailureKind.access) rethrow;
      } catch (error) {
        if (RegExp(r'\b(401|403|429)\b|授权|登录|付费|会员|限流|VIP',caseSensitive:false)
            .hasMatch('$error')) rethrow;
      }
      if (localOnly && !await _sourceAllowed(source)) {
        throw const FormatException('该来源已由后台撤销授权');
      }
      // An incompatible provider must not disable the built-in catalog.
    }
    return _baseCatalog(source, request);
  }

  Future<FilmCatalog> _baseCatalog(FilmSource source, VideoCatalogRequest request) async {
    final hongguo = HongguoPlayback.supported && isPackagedHongguo(source);
    final androidHongguo = hongguo && Platform.isAndroid;
    if (hongguo && request.operation == VideoCatalogOperation.categories) {
      try {
        final types = await HongguoCatalog.categories();
        return await _mapCatalog(source, {'class':[for(final e in types.entries) {'type_id':e.key,'type_name':e.value}]},request.page);
      } catch (_) { /* Retain the portable source's categories while offline. */ }
    }
    final catalog = switch (request.operation) {
      VideoCatalogOperation.recommendations => 'hg-feed',
      VideoCatalogOperation.category => request.category,
      _ => '',
    };
    if (hongguo && HongguoCatalog.recognizes(catalog)) {
      if (localOnly && categoryBlocked(source, [catalog])) return FilmCatalog([], {}, 1);
      final owner = await Prefs.currentScope();
      final result = await HongguoCatalog.browse(catalog, request.page, scope: '$owner|${source.selectionId}');
      if (requestScope?.cancelled == true || owner != await Prefs.currentScope()) throw const RequestCancelled();
      return _mapCatalog(source, result, request.page);
    }
    if (androidHongguo && request.operation == VideoCatalogOperation.category) {
      final result = await HongguoPlayback.androidCategoryCatalog(request.category, request.page);
      if (requestScope?.cancelled == true) throw const RequestCancelled();
      if (result != null) return _mapCatalog(source, result, request.page);
    }
    if (hongguo && request.operation == VideoCatalogOperation.search) {
      Object? publicFailure;
      Future<Map<String, dynamic>?> read(Future<dynamic> Function() search, {bool official = false}) async {
        try {
          final result = await search().timeout(const Duration(seconds: 12));
          return decodeVideoCatalog(result, request, engine: true);
        } on RequestCancelled { rethrow; }
        catch (error) { if (official) publicFailure ??= error; return null; }
      }
      final pages = await Future.wait([
        read(() async {
          try {
            return await HongguoPlayback.publicSearchCatalog(
              request.query, request.page, client, scope: requestScope,
            );
          } on RequestCancelled {
            rethrow;
          } catch (error) {
            publicFailure = error;
          }
          final call = (await _engine(source)).call;
          return call('search', [request.query, false, '${request.page}']);
        }, official: true),
        read(() => HongguoPlayback.searchCatalog(request.query, request.page, client)),
      ]);
      if (requestScope?.cancelled == true) throw const RequestCancelled();
      final publicIssue = pages[0] != null ? null : switch (publicFailure) {
        VideoSourceFailure(:final message) => '$message',
        TimeoutException() => '红果官网搜索请求超时',
        _ => '暂时无法连接红果官网搜索',
      };
      final warnings=[publicIssue,if(pages[1]?['searchWarning'] case final String warning)warning].whereType<String>().toList();
      final issue=warnings.isEmpty?null:warnings.join('；');
      if (pages.every((page) => page == null)) {
        throw FormatException('红果官网第 ${request.page} 页暂未加载（$issue）');
      }
      final result = HongguoPlayback.mergeSearchCatalogs(pages[0], pages[1], request.page);
      return _mapCatalog(source, result, request.page, searchPageIssue: issue);
    }
    if (hongguo && request.operation == VideoCatalogOperation.detail) {
      Object? publicFailure;
      final result = await HongguoPlayback.detailCatalog(request.id, () async {
        try {
          final call = (await _engine(source)).call;
          return decodeVideoCatalog(await call('detail', [request.id]), request, engine: true);
        } on RequestCancelled { rethrow; }
        on VideoSourceFailure catch (error) {
          if (error.kind == VideoSourceFailureKind.access) rethrow;
          publicFailure = error;
          return null;
        } catch (error) {
          if (RegExp(r'\bHTTP\s+(?:401|403)\b', caseSensitive: false).hasMatch('$error')) rethrow;
          publicFailure = error;
          return null;
        }
      }(), preferNativeEpisodes: androidHongguo);
      if (requestScope?.cancelled == true) throw const RequestCancelled();
      if (result == null) throw publicFailure ?? const FormatException('红果详情暂不可用');
      final catalog = await _mapCatalog(source, result, request.page);
      if (!catalog.movies.any((movie) => movie.id == request.id && movie.lanes.isNotEmpty)) {
        throw publicFailure ?? const FormatException('红果暂未返回可用分集，请重试');
      }
      return catalog;
    }
    final call = (await _engine(source)).call;
    if (source.isPortableGuoModule && request.operation == VideoCatalogOperation.recommendations) {
      final result = await call('category', ['', '${request.page}', false, <String, dynamic>{}]);
      if (requestScope?.cancelled == true) throw const RequestCancelled();
      return _mapCatalog(source, decodeVideoCatalog(result, request, engine:true), request.page);
    }
    dynamic result = switch (request.operation) {
      VideoCatalogOperation.detail => await call('detail', [request.id]),
      VideoCatalogOperation.search => await call('search', [request.query, false, '${request.page}']),
      VideoCatalogOperation.category => await call('category', [request.category, '${request.page}', false, <String, dynamic>{}]),
      _ => await call('home', [true]),
    };
    if (request.operation == VideoCatalogOperation.recommendations &&
        !(source.isSpider && result is Map && result['list'] is List)) {
      dynamic recommended;
      try { recommended = await call('__homeVod', []); }
      on RequestCancelled { rethrow; }
      on FormatException {
        if (!source.isSpider || result is! Map) rethrow;
      }
      if (recommended is Map && recommended['list'] is List) {
        result = {if (result is Map) ...result, ...recommended};
      }
    }
    if (requestScope?.cancelled == true) throw const RequestCancelled();
    var decoded = decodeVideoCatalog(result, request, engine: true);
    if (androidHongguo && (request.operation == VideoCatalogOperation.category ||
        request.operation == VideoCatalogOperation.recommendations)) {
      decoded = await HongguoPlayback.androidCategoryCovers(decoded);
      if (requestScope?.cancelled == true) throw const RequestCancelled();
    }
    return _mapCatalog(source, decoded, request.page);
  }
  Future<FilmCatalog> _mapCatalog(FilmSource source, Map<String, dynamic> body, int page,
      {String? searchPageIssue, Uri? mediaBase}) async {
    final rows = body['list'] is List ? body['list'] : body['items'];
    final movies = (rows is List ? rows : const []).whereType<Map>()
      .map((e) => FilmMovie.fromJson(Map<String, dynamic>.from(e), source, mediaBase: mediaBase)).where((e) => e.id.isNotEmpty).toList();
    if (rows is List && rows.isNotEmpty && movies.isEmpty) {
      throw const VideoSourceFailure.response('影片列表缺少可识别的作品 ID');
    }
    final types = <String, String>{};
    final rawTypes = body['class'] ?? body['types'] ?? body['categories'];
    if (rawTypes is List) {
      for (final item in rawTypes.whereType<Map>()) {
        final id = '${item['type_id'] ?? item['id'] ?? ''}';
        if (id.isNotEmpty) types[id] = '${item['type_name'] ?? item['name'] ?? id}';
      }
    }
    final blocked=localOnly ? (await AccountPolicy.current()).blocked(sourceSection == 'film' ? 'film' : 'book',
      source.webId.isEmpty?source.url.toString():source.webId, sourceSection) : <String>[];
    types.removeWhere((id,name)=>blocked.contains(id)||blocked.contains(name));
    movies.removeWhere((m)=>blocked.contains(m.typeId)||(m.typeId.isEmpty&&blocked.contains('__unclassified__')));
    final explicitPages = int.tryParse('${body['pagecount'] ?? body['page_count'] ?? body['total_pages'] ?? ''}');
    final total = int.tryParse('${body['total'] ?? ''}'), limit = int.tryParse('${body['limit'] ?? body['pagesize'] ?? ''}');
    final pages = explicitPages ?? (total != null && limit != null && limit > 0 ? (total / limit).ceil() :
      movies.isEmpty ? page : page + 1);
    return FilmCatalog(movies, types, pages, searchPageIssue: searchPageIssue);
  }
}

class FilmStore {
  static final sourceChanges = ValueNotifier<int>(0);
  static const sourcesKey = 'qiye_film_sources_v1';
  static const favoritesKey = 'qiye_film_favorites_v1';
  static const historyKey = 'qiye_film_history_v1';
  static Future<String> scopedKey(String key, [String? scope]) async => '${key}_${scope ?? await Prefs.currentScope()}';
  static Future<String> _readScoped(String key, [String? scope]) async {
    final account = scope ?? await Prefs.currentScope();
    final prefs = await SharedPreferences.getInstance(), scoped = await scopedKey(key, account);
    final current = prefs.getString(scoped);
    if (current != null) return current;
    // Move the pre-v0.2 local list only to the first account that opens it.
    if (!PrivacySpace.isLocalOnly(account) && prefs.getBool('qiye_migrated_$key') != true && prefs.getString(key) != null) {
      final old = prefs.getString(key)!;
      await prefs.setString(scoped, old); await prefs.setBool('qiye_migrated_$key', true);
      return old;
    }
    return '[]';
  }
  static Future<List<FilmSource>> sources({String? scope}) async {
    final account = scope ?? await Prefs.currentScope();
    if (PrivacySpace.isGuest(account)) return [];
    try {
      final data = jsonDecode(await _readScoped(sourcesKey, account));
      final rows = (data as List).map((e) => FilmSource.fromJson(e)).whereType<FilmSource>().toList();
      final bank = SourceBank(account);
      if (!await bank.serverManagedAccount()) return rows;
      final stored = await bank.variables('_account');
      final policy = stored['policy'] as Map;
      final grants = policy['sourceAccess'];
      final allowed = grants is Map ? grants['film'] : null;
      final grantState = await bank.variables('_film');
      final serverIds = grantState['authorizedIds'];
      return rows.where((s) => s.webId.isNotEmpty &&
        (serverIds is! List || serverIds.contains(s.webId)) &&
        (allowed == null || allowed is List && allowed.contains(s.webId))).toList();
    } catch (_) { return []; }
  }
  static final _sourceWrites = <String, Future<void>>{};
  static Future<T> _locked<T>(String scope, Future<T> Function() action) async {
    final previous = _sourceWrites[scope] ?? Future<void>.value();
    final release = Completer<void>(); _sourceWrites[scope] = release.future;
    await previous;
    try { return await action(); }
    finally { release.complete(); if (identical(_sourceWrites[scope], release.future)) _sourceWrites.remove(scope); }
  }
  static Future<void> _writeSources(List<FilmSource> value, String scope) async {
    final prefs = await SharedPreferences.getInstance(), key = await scopedKey(sourcesKey, scope);
    final encoded = jsonEncode(value.map((s) => s.toJson()).toList());
    if (prefs.getString(key) == encoded) return;
    await prefs.setString(key, encoded);
    sourceChanges.value++;
  }
  static Future<void> saveSources(List<FilmSource> value, {String? scope}) async {
    final account = scope ?? await Prefs.currentScope();
    await _locked(account, () => _writeSources(value, account));
  }
  static Future<void> addMissingSources(List<FilmSource> incoming, {required String scope}) =>
    _locked(scope, () async {
      final saved = await sources(scope: scope);
      final known = saved.map((source) => source.selectionId).toSet();
      final added = incoming.where((source) => known.add(source.selectionId)).toList();
      if (added.isNotEmpty) await _writeSources([...saved, ...added], scope);
    });
  static Future<List<FilmSource>> addSources(List<FilmSource> incoming, {String? scope}) async {
    final account = scope ?? await Prefs.currentScope();
    return _locked(account, () async {
      final saved = await sources(scope: account);
      for (final source in incoming) {
        final index = saved.indexWhere((old) => old.url == source.url);
        if (index < 0) { saved.add(source); }
        else {
          final old = saved[index];
          if (source.script['bundle'] is String && old.webId.isEmpty) {
            saved[index] = source;
          } else if (source.parsers.isNotEmpty || source.t4 ||
              source.script['modules'] != null || source.script['baseUrl'] != null) {
            saved[index] = FilmSource(old.name, old.url, old.headers, old.webId,
              old.status, old.reason, old.localCopy,
              {...old.script, ...source.script},
              source.parsers.isEmpty ? old.parsers : source.parsers, old.t4 || source.t4);
          }
        }
      }
      await _writeSources(saved, account); return saved;
    });
  }
  static Future<void> replaceLocalSources(List<FilmSource> incoming, {required String scope}) => _locked(scope, () async {
    final current = await sources(scope: scope), local = {for (final s in incoming) s.url.toString(): s};
    final merged = <FilmSource>[];
    for (final source in current.where((s) => s.webId.isEmpty && s.script['bundle'] is String)) {
      local[source.url.toString()] = source;
    }
    for (final source in current.where((s) => s.webId.isNotEmpty)) {
      final copy = local.remove(source.url.toString());
      merged.add(FilmSource(source.name, source.url, copy?.headers ?? (source.localCopy ? const {} : source.headers),
        source.webId, source.status, source.reason, copy != null, copy?.script ?? source.script, copy?.parsers ?? source.parsers, copy?.t4 ?? source.t4));
    }
    merged.addAll(local.values); await _writeSources(merged, scope);
  });
  static Future<List<FilmSource>> mergeSources(List<Map<String, dynamic>> rows, {required String scope}) =>
    _locked(scope, () async {
      final merged = mergeWebFilmSources(await sources(scope: scope), rows);
      final bank = SourceBank(scope), grantState = await SourceBank(scope).variables('_film');
      await bank.saveVariables('_film', {...grantState, 'authorizedIds': [
        for (final row in rows) if (row['id'] is String) row['id'] as String,
      ]});
      await _writeSources(merged, scope); return merged;
    });
  static Future<List<FilmSource>> removeLocalSource(FilmSource target, {String? scope}) async {
    final account = scope ?? await Prefs.currentScope();
    return _locked(account, () async {
      final saved = await sources(scope: account), index = saved.indexWhere((s) =>
        target.webId.isNotEmpty ? s.webId == target.webId : s.webId.isEmpty && s.url == target.url);
      if (index >= 0 && saved[index].localCopy) {
        final old = saved[index];
        if (old.webId.isNotEmpty) { saved[index] = FilmSource(old.name, old.url, const {}, old.webId, old.status, old.reason, false, old.script, old.parsers, old.t4); }
        else { saved.removeAt(index); }
        await _writeSources(saved, account);
      }
      return saved;
    });
  }
  static Future<bool> oldestFirst(String section) async {
    final key = PrivacySpace.instance.storageKey('qiye_film_sort_$section');
    return (await SharedPreferences.getInstance()).getBool(key) ?? false;
  }
  static Future<void> setOldestFirst(String section, bool value) async {
    final key = PrivacySpace.instance.storageKey('qiye_film_sort_$section');
    await (await SharedPreferences.getInstance()).setBool(key, value);
  }
  static Future<List<Map<String, dynamic>>> legacyRows(String key, {String? scope}) async {
    try {
      final value = jsonDecode(await _readScoped(key,scope)) as List;
      return value.whereType<Map>().map((e) => Map<String,dynamic>.from(e)).toList();
    } catch (_) { return []; }
  }

  static Future<List<Map<String,dynamic>>> rows(String key, {String? scope}) async {
    final kind = key == favoritesKey ? 'shelf' : 'history';
    return (await DeviceSync(scope ?? await Prefs.currentScope()).books(kind))
        .where((work)=>work.url.startsWith('film://')).map((work)=>{
      'sourceUrl':work.raw['filmSourceUrl'],'sourceId':work.raw['filmSourceId'],
      'origin':work.sourceUrl,'id':workId(work),'name':work.name,'cover':work.cover,
      'sourceName':work.raw['originName'],'time':work.raw[kind=='shelf'?'_shelfAddedAt':'_lastSeen'],
    }).toList();
  }

  static String workId(Work work) {
    final explicit = '${work.raw['filmId'] ?? ''}';
    return explicit.isNotEmpty ? explicit : Uri.tryParse(work.url)?.pathSegments.lastOrNull ?? '';
  }

  static bool matchesSource(Work work, FilmSource source) {
    final sourceId = source.webId;
    return sourceId.isNotEmpty
        ? work.sourceUrl == 'film:$sourceId' || work.raw['filmSourceId'] == sourceId
        : work.sourceUrl == 'film:${source.url}' && work.raw['filmSourceUrl'] == source.url.toString();
  }

  static Work asWork(Map<String,dynamic> row) {
    final web = '${row['sourceId'] ?? ''}', uri = '${row['sourceUrl'] ?? ''}', id = '${row['id'] ?? ''}';
    final origin = web.isNotEmpty ? web : uri;
    return Work.fromJson({'name':row['name'],'coverUrl':row['cover'] ?? row['coverUrl'] ?? '',
      'intro':row['intro'] ?? '',
      'origin':'film:$origin','originName':row['sourceName'] ?? '影视',
      'bookUrl':'film://${Uri.encodeComponent(origin)}/${Uri.encodeComponent(id)}',
      '_category':'film','filmRecord':true,'filmId':id,'filmSourceUrl':uri,'filmSourceId':web});
  }

  static Work work(FilmSource source, FilmMovie movie, {Work? record}) {
    final fresh = asWork({
      'sourceUrl':source.url.toString(),'sourceId':source.webId,'sourceName':source.name,
      'id':movie.id,'name':movie.name,'cover':movie.cover,'intro':movie.intro,
    });
    if (record == null) return fresh;
    return Work.fromJson({
      ...fresh.raw, '_syncKey': libraryWorkKey(record),
      if (fresh.cover.isEmpty) 'coverUrl': record.cover,
      if (fresh.intro.isEmpty) 'intro': record.intro,
    });
  }

  static Future<bool> favorite(FilmSource source, FilmMovie movie) async =>
      (await DeviceSync(await Prefs.currentScope()).shelf()).any((item)=>
          item.url.startsWith('film://') && matchesSource(item,source) && workId(item)==movie.id);

  static Future<void> touch(String key, FilmSource source, FilmMovie movie) async =>
      DeviceSync(await Prefs.currentScope()).writeBooks(key==favoritesKey?'shelf':'history',[work(source,movie)]);

  static Future<void> remove(String key, FilmSource source, String id) async =>
      DeviceSync(await Prefs.currentScope()).writeBooks(key==favoritesKey?'shelf':'history',
          [work(source,FilmMovie(id,'','','','',[]))],deleted:true);

  static Future<Map<String,dynamic>> progress(FilmSource source, FilmMovie movie, {QiyeWebBridge? web}) =>
      progressForWork(work(source, movie));

  static Future<Map<String,dynamic>> progressForWork(Work item, {String? scope}) async {
    final owner = scope ?? await Prefs.currentScope(), sync = DeviceSync(owner);
    var saved = await sync.progress(item);
    final sourceUrl = '${item.raw['filmSourceUrl'] ?? ''}';
    if (sourceUrl.isNotEmpty && workId(item).isNotEmpty) {
      final suffix = base64Url.encode(utf8.encode('$sourceUrl|${workId(item)}'));
      final prefs = await SharedPreferences.getInstance(), scopedKey='qiye_film_progress_${owner}_$suffix';
      var legacy = await Prefs.jsonMap(scopedKey);
      final oldKey = 'qiye_film_progress_$suffix';
      if (legacy.isEmpty && !PrivacySpace.isLocalOnly(owner) && prefs.getBool('qiye_migrated_$oldKey') != true) {
        legacy = await Prefs.jsonMap(oldKey);
        if (legacy.isNotEmpty) {
          await prefs.setString(scopedKey,jsonEncode(legacy));
          await prefs.setBool('qiye_migrated_$oldKey',true);
        }
      }
      final legacyTime=DeviceSync.time(legacy['updatedAt']);
      if (legacy.isNotEmpty && (saved==null || legacyTime>LibraryDatabase.progressTime(saved,DeviceSync.time(saved['updatedAt'])))) {
        await sync.saveProgress(item,legacy,legacyTime);
        saved=await sync.progress(item);
      }
    }
    if (saved != null) {
      if (!saved.containsKey('line')) return saved;
      return {
        'lane':saved['line'],'episode':saved['index'],
        'milliseconds':((saved['seconds'] as num? ?? 0)*1000).round(),
        'updatedAt':LibraryDatabase.progressTime(saved,DeviceSync.time(saved['updatedAt'])),
        'cleared':saved['resetAt']!=null && DeviceSync.time(saved['resetAt'])>=DeviceSync.time(saved['clientUpdatedAt']),
      };
    }
    return {};
  }

  static ReadProgress displayProgress(Map<String, dynamic> value) =>
      ReadProgress.fromJson({...value, 'chapter': value['episode']});

  static Future<void> clearProgress(FilmSource source, FilmMovie movie) =>
      clearWorkProgress(work(source, movie));

  static Future<void> clearWorkProgress(Work item, {String? scope}) async {
    final sync = DeviceSync(scope ?? await Prefs.currentScope()), at = DeviceSync.mutationTime();
    final sourceId = '${item.raw['filmSourceId'] ?? ''}';
    await sync.saveProgress(item,{'cleared':true,'updatedAt':at},at,notify:true,
        syncRecord:sourceId.isEmpty,
        operation:sourceId.isEmpty?null:(route:'progress/reset',body:{
          'category':'film','sourceId':sourceId,'id':workId(item),'updatedAt':at}));
  }

  static Future<void> saveProgress(FilmSource source, FilmMovie movie, int lane, int episode,
      Duration position, {String? scope, Work? record}) async {
    final sync = DeviceSync(scope ?? await Prefs.currentScope()), at = DeviceSync.mutationTime();
    await sync.saveProgress(work(source,movie,record:record),{'lane':lane,'episode':episode,
      'milliseconds':position.inMilliseconds,'updatedAt':at,'cleared':false},at,
      syncRecord:source.webId.isEmpty,
      operation:source.webId.isEmpty?null:(route:'film/progress',body:{
        'sourceId':source.webId,'id':movie.id,'name':movie.name,'line':lane,'index':episode,
        'seconds':position.inMilliseconds/1000,'writer':'app-film-${await DeviceIdentity.id()}',
        'sequence':DateTime.now().microsecondsSinceEpoch,'updatedAt':at,
      }));
  }
}
