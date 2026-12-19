import 'dart:async';
import 'dart:convert';
import 'backend.dart' show Prefs;
import 'appearance.dart';
import 'film_backend.dart';
import 'guo_module_sync.dart';
import 'package:flutter/foundation.dart';
import 'models.dart';
import 'privacy_state.dart';
import 'source_bank.dart';
import 'web_bridge.dart';
import 'web_sync.dart';
import 'video_source_adapter.dart';

class SourceSync {
  static final progress = ValueNotifier<(int,int)>((0,0));
  static final _pending = <String, Future<void>>{};
  static final _epochs = <String,int>{};
  static final _catalogs = <String, Future<List<SourceRule>>>{};
  static String key(SourceBank bank,String url) => '${bank.scope}|$url';
  static Future<List<SourceRule>> catalog(QiyeWebBridge web,SourceBank bank) async {
    final key = '${bank.scope}|${web.base}';
    final existing = _catalogs[key];
    if (existing != null) return existing;
    final task = _readCatalog(web, bank);
    _catalogs[key] = task;
    try { return await task; }
    finally { if (identical(_catalogs[key], task)) _catalogs.remove(key); }
  }
  static Future<List<SourceRule>> _readCatalog(QiyeWebBridge web,SourceBank bank) async {
    final data = await web.request('app/state', query: const {'dramaPackages': '1', 'guo': '2', 'hg': '1'});
    if (await Prefs.currentScope() != bank.scope) return bank.catalog();
    final revision = data['sourcePolicyVersion'] == 1 ? data['sourcePolicyRevision'] as String? : null;
    if (PrivacySpace.isPrivate(bank.scope) && revision?.split(':').contains('private')!=true) return bank.catalog();
    final rows = (data['bookSources'] as List).whereType<Map>().map((v) =>
      SourceRule.fromJson({...Map<String,dynamic>.from(v), 'accountSource': true})).toList();
    if (revision != null && rows.any((source) => source.serverCategories?.isNotEmpty != true)) {
      throw const FormatException('账号服务器返回了无效的书源栏目');
    }
    final packages = data['dramaPackages'];
    final guo = revision != null && data['guoModules'] is List
        ? GuoModuleSync(web, bank.scope, data['guoModules'] as List) : null;
    final before = await bank.catalog();
    final localUpdates = <String, SourceRule>{};
    final previous = {for (final rule in before) rule.url: rule};
    bool moduleChanged = false;
    String? updateDigest(SourceRule? rule) {
      final video = rule?.raw['videoSource'];
      final script = video is Map ? video['script'] : null;
      final update = script is Map ? script['guoUpdate'] : null;
      return update is Map ? update['digest'] as String? : null;
    }
    if (revision != null && packages is List && packages.isNotEmpty) {
      final cached = {
        for (final rule in before)
          if (rule.url.startsWith('qiye-drama:')) rule.url: FilmSource.fromJson(rule.raw['videoSource']),
      };
      for (var start = 0; start < packages.length; start += 4) {
        if (await Prefs.currentScope() != bank.scope) return bank.catalog();
        final hydrated = await Future.wait(packages.skip(start).take(4).whereType<Map>().map((raw) async {
          final id = raw['id'], sourceUrl = raw['sourceUrl'];
          if (id is! String || !RegExp(r'^[a-f0-9]{24}$').hasMatch(id) || sourceUrl != 'qiye-drama:$id') return null;
          final row = await QiyeSync.hydrateSourcePackage(web, Map<String, dynamic>.from(raw),
            cached[sourceUrl], bank.scope, endpoint: 'app/drama/package');
          final source = FilmSource.fromJson(row, fromWeb: true);
          if (source == null || !source.usable || source.script['bundle'] is! String) {
            // Keep an authorized source visible when its package fails to sync.
            // This does not grant any source omitted by the server.
            final pending = FilmSource('${raw['name'] ?? '待同步短剧源'}', Uri(), const {},
              id, 'runtime', '该源已获授权，但源包尚未同步成功，请刷新源列表', false);
            final rule = VideoSourceAdapter.asManagedRule(pending, sourceUrl as String);
            return SourceRule.fromJson({...rule.raw, 'bookSourceGroup': '同步失败 · 请刷新源列表'});
          }
          final rule = VideoSourceAdapter.asManagedRule(source, sourceUrl as String);
          if (guo == null) return rule;
          final updated = await guo.apply(rule);
          if (updateDigest(updated) != updateDigest(previous[rule.url])) moduleChanged = true;
          return updated;
        }));
        rows.addAll(hydrated.whereType<SourceRule>());
      }
    }
    if (await Prefs.currentScope() != bank.scope) return bank.catalog();
    if (guo != null && data['account'] is Map && data['account']['isMain'] == true) {
      final local = before.where((r) => r.raw['localOnly'] == true &&
          r.raw['channelScope'] == 'drama' && r.videoModuleId != null).toList();
      for (var i = 0; i < local.length; i += 4) {
        if (await Prefs.currentScope() != bank.scope) return bank.catalog();
        await Future.wait(local.skip(i).take(4).map((rule) async {
          final updated = await guo.apply(rule, ownerLocal: true);
          if (!identical(updated, rule)) localUpdates[rule.url] = updated;
        }));
      }
    }
    if (await Prefs.currentScope() != bank.scope) return bank.catalog();
    final changed = moduleChanged || localUpdates.isNotEmpty || revision != await bank.policyRevision();
    final order=data['sourceOrder'];
    final ranks=<String,Map<String,int>>{};
    if (order is Map) {
      for (final entry in order.entries) {
        if (entry.value is! List || parseKind('${entry.key}')==null) continue;
        final ids=(entry.value as List).whereType<String>().toList();
        for (var i=0;i<ids.length;i++) (ranks[ids[i]]??={})['${entry.key}']=i;
      }
    }
    await bank.saveServerCatalog([
      for (final row in rows) ranks.containsKey(row.url)
          ? SourceRule.fromJson({...row.raw,'qiyeSourceRank':ranks[row.url]}) : row,
    ],revision,localUpdates:localUpdates);
    if (changed && revision != null) await Prefs.saveCategoryCache(bank.scope, {});
    if (data['account'] is Map) {
      final prefs=await bank.variables('_account');prefs['policy']=data['account'];
      await bank.saveVariables('_account',prefs);
    }
    final catalog=await bank.catalog();
    if (PrivacySpace.isPrivate(bank.scope) && revision!=null) {
      await qiyeAppearance.reconcilePrivateReadingSources(bank.scope,catalog,data);
    }
    return catalog;
  }
  static Future<SourceRule> ensure(QiyeWebBridge web,SourceBank bank,SourceRule source) async {
    final stored=await bank.rule(source.url);
    if(stored!=null) return stored;
    final pending=_pending[key(bank,source.url)];
    if(pending!=null) await pending;
    final cached=await bank.rule(source.url);if(cached!=null)return cached;
    await batch(web,bank,[source]);
    final rule=await bank.rule(source.url);
    if(rule==null) throw const FormatException('书源规则尚未同步到本机，请连接服务器完成首次同步');
    return rule;
  }
  static Future<void> batch(QiyeWebBridge web,SourceBank bank,List<SourceRule> sources,{int? epoch}) async {
    final data=await web.request('app/source-rules',body:{'sources':sources.map((s)=>s.url).toList()},timeout:const Duration(seconds:60));
    if(await Prefs.currentScope()!=bank.scope || (epoch!=null && _epochs[bank.scope]!=epoch))return;
    final allowed=(await bank.catalog()).map((s)=>s.url).toSet();
    for(final row in (data['items'] as List).whereType<Map>()) {
      final id='${row['sourceUrl'] ?? ''}';if(!allowed.contains(id)) continue;
      if(row['mode']=='server') {
        await bank.saveRule({...sources.firstWhere((s)=>s.url==id).raw,'executionMode':'server','accountSource':true});
      } else if(row['rule'] is Map) { await bank.saveRule({...Map<String,dynamic>.from(row['rule']), 'accountSource': true}); }
    }
    // Older Read servers may export only some rules in a batch. Retry missing
    // entries individually so their alternate /getbookSources path can run.
    if(sources.length>1){
      final received=(data['items'] as List).whereType<Map>().map((r)=>'${r['sourceUrl']}').toSet();
      final missing=sources.where((s)=>!received.contains(s.url)).toList();
      for(var i=0;i<missing.length;i+=3){
        if(await Prefs.currentScope()!=bank.scope||(epoch!=null&&_epochs[bank.scope]!=epoch))return;
        await Future.wait(missing.skip(i).take(3).map((s)async{try{await batch(web,bank,[s],epoch:epoch);}catch(_){}}));
      }
    }
  }
  static Future<void> synchronize(QiyeWebBridge web,SourceBank bank,List<SourceRule> sources) async {
    sources = sources.where((source) => source.raw['localOnly'] != true && !VideoSourceAdapter.supports(source)).toList();
    final epoch=(_epochs[bank.scope]??0)+1;_epochs[bank.scope]=epoch;
    progress.value=(0,sources.length);var completed=0;
    // Small bounded batches avoid hundreds of individual requests and never
    // run content through the project's server once rules are on the device.
    for(var i=0;i<sources.length;i+=20) {
      if(_epochs[bank.scope]!=epoch)return;
      final rows=sources.skip(i).take(20).toList();
      final task=batch(web,bank,rows,epoch:epoch);
      for(final s in rows){_pending[key(bank,s.url)]=task;}
      try{await task;}catch(_){/* Existing rules stay usable after a failed sync. */}
      finally{for(final s in rows){if(identical(_pending[key(bank,s.url)],task))_pending.remove(key(bank,s.url));}}
      completed=0;for(final source in sources){if(await bank.rule(source.url)!=null)completed++;}
      progress.value=(completed,sources.length);
    }
  }
  static Map<String,dynamic>? parseExport(dynamic value,String url) {
    for(var depth=0;depth<6;depth++) {
      if(value is String){try{value=jsonDecode(value);continue;}catch(_){return null;}}
      if(value is List){for(final row in value){final found=parseExport(row,url);if(found!=null)return found;}return null;}
      if(value is Map){if(value['bookSourceUrl']==url)return Map<String,dynamic>.from(value);value=value['data']??value['json'];continue;}
      return null;
    }
    return null;
  }
}

