import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'native_files.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'models.dart';
import 'source_package.dart';

/// Full rules and routing are device-owned and isolated by the signed-in account.
class SourceBank {
  static final policyChanges = ValueNotifier<int>(0);
  final String scope;
  final String? rootPath;
  static Future<String?>? _nativeRoot;
  static final _catalogWrites = <String, Future<void>>{};
  const SourceBank(this.scope,{this.rootPath});
  Future<Directory?> directory() async {
    final root=rootPath ?? await (_nativeRoot ??= () async {
      try{return await NativeFiles.rootPath();}on MissingPluginException{return null;}
    }());
    return root==null?null:Directory('${Directory(root).parent.path}/QiyeSourceRules/${sha256.convert(utf8.encode(scope))}');
  }
  Future<File?> ruleFile(String url) async {
    final dir=await directory();return dir==null?null:File('${dir.path}/${sha256.convert(utf8.encode(url))}.json');
  }
  String key(String part) => 'qiye.rules.v1.$scope.$part';
  String ruleKey(String url) => key('rule.${base64Url.encode(utf8.encode(url))}');
  /// Ordinary server accounts cannot widen their grants using local copies.
  Future<bool> serverManagedAccount() async {
    if (await policyRevision() == null) return false;
    final account = await variables('_account');
    return account['policy'] is Map && (account['policy'] as Map)['isMain'] == false;
  }
  Future<List<SourceRule>> catalog({bool includeUnmanaged = false}) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final rows = (jsonDecode(prefs.getString(key('catalog')) ?? '[]') as List)
        .whereType<Map>().where((row) {
          final video = row['videoSource'];
          return video is! Map || !retiredPackagedSource(video['script']);
        }).map((v) => SourceRule.fromJson(Map<String, dynamic>.from(v))).toList();
      if (includeUnmanaged || !await serverManagedAccount()) return rows;
      final rawGrants = prefs.getString(key('server-source-grants'));
      final grants = rawGrants == null ? null : jsonDecode(rawGrants) as Map;
      return [
        for (final source in rows)
          if (source.raw['accountSource'] == true && source.serverCategories != null &&
              (grants == null || grants[source.url] is List))
            grants == null ? source : SourceRule.fromJson({
              ...source.raw, 'bookSourceCategories': grants[source.url],
            }),
      ];
    } catch (_) { return []; }
  }
  Future<String?> policyRevision() async =>
    (await SharedPreferences.getInstance()).getString(key('server-policy'));

  Future<void> discardUnscopedCatalog() => _catalogWrite(() async {
    if ((await policyRevision())?.split(':').contains('private') == true) return;
    await _saveCatalog((await catalog()).where((source)=>source.raw['accountSource']!=true).toList(),preserveLocal:false);
    await (await SharedPreferences.getInstance()).remove(key('server-policy'));
  });

  Future<void> saveServerCatalog(List<SourceRule> sources, String? revision,
      {Map<String, SourceRule> localUpdates = const {}}) => _catalogWrite(() async {
    final prefs = await SharedPreferences.getInstance();
    if (revision == null && prefs.containsKey(key('server-policy'))) {
      throw const FormatException('账号服务器未返回当前书源权限');
    }
    // Compare inside the write queue. Never resurrect a deleted or edited
    // local module, and never turn a local update into a server grant.
    final merged = List<SourceRule>.of(sources);
    if (localUpdates.isNotEmpty) {
      for (final old in await catalog(includeUnmanaged: true)) {
        final update = localUpdates[old.url];
        if (update == null || old.raw['localOnly'] != true || old.serverCategories != null ||
            old.raw['channelScope'] != 'drama' || sources.any((s) => s.url == old.url)) continue;
        final video = old.raw['videoSource'], next = update.raw['videoSource'];
        if (video is! Map || next is! Map || video['script'] is! Map || next['script'] is! Map) continue;
        final script = Map<String, dynamic>.from(video['script'] as Map);
        final updated = next['script'] as Map;
        if (script['bundle'] != updated['bundle'] || script['api'] != updated['api']) continue;
        script.remove('guoUpdate');
        if (updated['guoUpdate'] is Map) script['guoUpdate'] = updated['guoUpdate'];
        merged.add(SourceRule.fromJson({...old.raw, 'videoSource': {...video,'script':script}}));
      }
    }
    await _saveCatalog(merged);
    if (revision != null) await prefs.setString(key('server-policy'), revision);
    if (revision != null) {
      await prefs.setString(key('server-source-grants'), jsonEncode({
        for (final source in sources) source.url: [
          for (final kind in source.serverCategories ?? <MediaKind>{}) kind.name,
        ],
      }));
    }
    policyChanges.value++;
  });

  Future<void> saveCatalog(List<SourceRule> sources) {
    final rows = List<SourceRule>.of(sources);
    return _catalogWrite(() => _saveCatalog(rows));
  }
  Future<void> addMissingSources(List<SourceRule> incoming) => _catalogWrite(() async {
    final saved = await catalog(includeUnmanaged: true);
    final known = saved.map((source) => source.url).toSet();
    final added = incoming.where((source) => known.add(source.url)).toList();
    if (added.isNotEmpty) await _saveCatalog([...saved, ...added]);
  });
  Future<void> mergeLocalDramaSources(List<SourceRule> incoming) => _catalogWrite(() async {
    final catalog = {for (final source in await this.catalog(includeUnmanaged: true)) source.url: source};
    for (final source in incoming) {
      if (source.raw['channelScope'] != 'drama' || source.raw['localOnly'] != true) throw const FormatException('短剧来源配置无效');
      if (catalog[source.url] == null || (catalog[source.url]!.serverCategories == null && catalog[source.url]!.raw['channelScope'] == 'drama')) catalog[source.url] = source;
    }
    await _saveCatalog(catalog.values.toList());
  });
  // A foreground repair only fills a missing module on the existing rule.
  // Concurrent catalog changes, edits, disabled rows and withdrawals win.
  Future<void> attachHongguoStandby(SourceRule original, Map update, String snapshot,
      bool Function() cancelled) => _catalogWrite(() async {
    if (cancelled() || snapshot != await policyRevision() ||
        update['moduleId'] != 'hongguo' || update['standby'] != true) return;
    final rows = await catalog(includeUnmanaged: true);
    final index = rows.indexWhere((r) => r.url == original.url && r.enabled);
    if (index < 0) return;
    final current = rows[index], video = current.raw['videoSource'];
    if (video is! Map || video['script'] is! Map ||
        current.raw['channelScope'] != 'drama' || current.videoModuleId != 'hongguo' ||
        current.raw['localOnly'] != original.raw['localOnly'] ||
        jsonEncode(video) != jsonEncode(original.raw['videoSource'])) return;
    final script = video['script'] as Map;
    if (script['guoUpdate'] != null) return;
    final updated = SourceRule.fromJson({...current.raw, 'videoSource': {
      ...video, 'script': {...script, 'guoUpdate': update},
    }});
    final prefs = await SharedPreferences.getInstance();
    if (cancelled()) return;
    await saveRule(updated.raw);
    rows[index] = updated;
    await prefs.setString(key('catalog'), jsonEncode(rows.map((s) => s.toSummaryJson()).toList()));
  });

  Future<void> _catalogWrite(Future<void> Function() action) {
    final next = (_catalogWrites[scope] ?? Future<void>.value()).then((_) => action());
    final tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _catalogWrites[scope] = tail;
    return next.whenComplete(() { if (identical(_catalogWrites[scope], tail)) _catalogWrites.remove(scope); });
  }
  Future<void> _saveCatalog(List<SourceRule> sources,{bool preserveLocal=true}) async {
    // Validate the complete batch before changing either the catalog or rules.
    for (final source in sources) {
      if (source.url.isEmpty) throw const FormatException('书源规则缺少地址');
      if (utf8.encode(jsonEncode(source.raw)).length > 256 * 1024) throw const FormatException('单个书源规则超过 256KB');
    }
    final prefs = await SharedPreferences.getInstance();
    final old = await catalog(includeUnmanaged: true);
    final previous = {for (final source in old) source.url: source};
    sources = [for (final source in sources)
      if (source.serverCategories == null && previous[source.url]?.raw['channelScope'] != null)
        SourceRule.fromJson({...source.raw,
          'channelScope': previous[source.url]!.raw['channelScope'],
          'localOnly': previous[source.url]!.raw['localOnly'] == true})
      else source];
    final incoming = sources.map((s)=>s.url).toSet();
    if (preserveLocal) sources = [...sources, ...old.where((s)=>s.raw['localOnly']==true&&!incoming.contains(s.url))];
    final allowed = sources.map((s) => s.url).toSet();
    for (final source in sources) {
      if (source.raw['ruleSearch'] is Map || source.raw['ruleToc'] is Map || source.raw['videoSource'] is Map) await saveRule(source.raw);
    }
    await prefs.setString(key('catalog'), jsonEncode(sources.map((s) => s.toSummaryJson()).toList()));
    // A successful authoritative sync removes revoked rules; failed syncs never do.
    for (final source in old) {
      if (!allowed.contains(source.url)) {
        try {
          await prefs.remove(ruleKey(source.url));
          final file=await ruleFile(source.url);if(file!=null&&await file.exists())await file.delete();
        } catch (_) { /* Revoked rules are unreachable; cleanup can be retried. */ }
      }
    }
  }
  Future<void> saveRule(Map<String, dynamic> rule) async {
    final url = '${rule['bookSourceUrl'] ?? ''}';
    if (url.isEmpty) throw const FormatException('书源规则缺少地址');
    final text=jsonEncode(rule);
    if(utf8.encode(text).length>256*1024)throw const FormatException('单个书源规则超过 256KB');
    final file=await ruleFile(url);
    if(file==null){await(await SharedPreferences.getInstance()).setString(ruleKey(url),text);return;}
    await file.parent.create(recursive:true);
    final temporary=File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    try{await temporary.writeAsString(text,flush:true);await temporary.rename(file.path);}
    finally{if(await temporary.exists())await temporary.delete();}
    await(await SharedPreferences.getInstance()).remove(ruleKey(url));
  }
  Future<SourceRule?> rule(String url) async {
    if (await serverManagedAccount() && !(await catalog()).any((s) => s.enabled && s.url == url)) return null;
    try {
      final file=await ruleFile(url);
      if(file!=null&&await file.exists()){
        if(await file.length()>256*1024)throw const FormatException('本机书源文件过大');
        return SourceRule.fromJson(Map<String,dynamic>.from(jsonDecode(await file.readAsString())));
      }
      final raw = (await SharedPreferences.getInstance()).getString(ruleKey(url));
      if(raw==null)return null;
      final rule=Map<String,dynamic>.from(jsonDecode(raw));
      if(file!=null)await saveRule(rule);
      return SourceRule.fromJson(rule);
    } catch (_) { return null; }
  }
  Future<bool> serverOnly(SourceRule source) async {
    if (source.raw['accountSource'] == true && source.raw['executionMode'] == 'server') return true;
    final prefs = await SharedPreferences.getInstance();
    final mode = prefs.getString(key('mode.${source.url}'));
    if (mode != null) return mode == 'server';
    return source.raw['executionMode'] == 'server' || source.raw['requiresServer']==true || source.isQiyeAggregate;
  }
  Future<void> setServerOnly(SourceRule source, bool value) async =>
    (await SharedPreferences.getInstance()).setString(key('mode.${source.url}'), value ? 'server' : 'local');
  Future<Map<String, dynamic>> variables(String url) async {
    try { return Map<String, dynamic>.from(jsonDecode((await SharedPreferences.getInstance()).getString(key('vars.$url')) ?? '{}')); }
    catch (_) { return {}; }
  }
  Future<void> saveVariables(String url, Map<String, dynamic> value) async {
    final prefs = await SharedPreferences.getInstance(), name = key('vars.$url');
    final encoded = jsonEncode(value), changed = prefs.getString(name) != encoded;
    await prefs.setString(name, encoded);
    if (url == '_account' && changed) policyChanges.value++;
  }
}


