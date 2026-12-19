import 'privacy_state.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'models.dart';
import 'account_tools.dart';
import 'request_scope.dart';
import 'web_bridge.dart';
import 'direct_media.dart';
import 'source_bank.dart';
import 'source_sync.dart';
import 'local_source_engine.dart';
import 'device_sync.dart';
import 'disk_cache.dart';
import 'library_database.dart';
import 'account_policy.dart';
import 'video_source_adapter.dart';
import 'video_script_runtime.dart';
import 'media_link_freshness.dart';

class _ComicChapterMismatch extends FormatException {
  const _ComicChapterMismatch()
      : super('当前漫画章节与最新目录无法唯一匹配，请返回目录刷新后重试');
}

class QReadBackend {
  final String baseUrl, apiPath;
  String? token;
  final http.Client client;
  final Duration readTimeout;
  final bool enableLocalSources;
  final String? spaceScope;
  bool get guestLocal => spaceScope != null && PrivacySpace.isGuest(spaceScope!);
  bool get localOnly => spaceScope != null && PrivacySpace.isLocalOnly(spaceScope!);
  Future<String> get _owner async => spaceScope ?? await Prefs.currentScope();
  final Future<QiyeWebBridge?> Function()? webProvider;
  final _progressWriter = 'app-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
  int _progressSequence = 0;
  final _voiceCache = <String, Map<String, dynamic>>{};
  final _voicePending = <String, Future<Map<String, dynamic>>>{};
  final _requiredAudioVoices = <String>{};
  final _searchCache = <String, ({DateTime time, List<Work> rows})>{};
  final _aggregateCache = <String, ({DateTime time, Uri base, Map<String, dynamic> vars, Map<String, dynamic> more})>{};
  final _webChapters = <String, ({DateTime time, List<Chapter> chapters})>{};
  final _webChapterInflight = <String, Future<List<Chapter>>>{};
  final _videoScripts = <String, VideoScriptSession>{};
  final _videoDetails = VideoDetailSession();
  QReadBackend(this.baseUrl, {this.apiPath = 'api/5', this.token,
      this.readTimeout = const Duration(seconds: 20), this.enableLocalSources = false,
      http.Client? client, this.webProvider, this.spaceScope}) : client = client ?? http.Client();

  bool get contentIsPlainText => false;
  QReadBackend playbackClient() => QReadBackend(baseUrl, apiPath: apiPath, token: token,
    readTimeout: readTimeout, webProvider: webProvider, enableLocalSources: enableLocalSources, spaceScope: spaceScope);

  Uri get server {
    final uri = Uri.parse(baseUrl.trim());
    if (!uri.hasAuthority || !['http', 'https'].contains(uri.scheme) ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw const FormatException('请填写有效的 HTTP/HTTPS 服务器地址');
    }
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/*$'), '/'));
  }

  Uri endpoint(String path, [Map<String, String> query = const {}, bool auth = true, bool privateSource = false]) {
    final uri = server.resolve('${apiPath.replaceAll(RegExp(r'^/|/$'), '')}/$path');
    return uri.replace(queryParameters: {
      ...query, if (auth && (!localOnly || privateSource) && token?.isNotEmpty == true) 'accessToken': token!,
    });
  }

  Future<bool> _privateSourceRequest(String path, Map<String, String> fields) async {
    const readRoutes = {
      'searchBook', 'exploreBook', 'getBookSourcesExploreUrl', 'getVariable', 'getopenurl',
      'getChapterListNew', 'getChapterList', 'getBookContentNew', 'getBookContent',
    };
    final scope = spaceScope;
    if (scope == null || !PrivacySpace.isPrivate(scope) || !readRoutes.contains(path) ||
        token?.isNotEmpty != true || scope != await Prefs.currentScope()) return false;
    final url = fields['bookSourceUrl'];
    if (url == null) return false;
    final bank = SourceBank(scope);
    final source = (await bank.catalog()).where((row) => row.enabled && row.url == url).firstOrNull;
    return source != null && await bank.serverOnly(await bank.rule(url) ?? source) &&
        scope == await Prefs.currentScope();
  }

  Future<http.Response> receive(String path, Future<http.Response> response,
      Duration timeout) async {
    try { return await response.timeout(timeout); }
    on TimeoutException {
      throw FormatException('$path 请求超时，请重试或在设置中检测书源与书架');
    } on http.ClientException {
      throw FormatException('$path 网络连接失败，请检查服务器地址和网络');
    }
  }

  // The deployed QRead client sends read parameters as POST form fields.
  // Keep accessToken in the URL because the server's page cache uses it.
  Future<http.Response> request(String path, {String method = 'POST',
      Map<String, String> fields = const {}, bool auth = true, Duration? timeout,
      RequestScope? scope}) async {
    if (guestLocal) throw const FormatException('访客模式只使用本机资料');
    if (localOnly && !await _privateSourceRequest(path, fields)) {
      throw const FormatException('此源需要先同步可用规则或连接账号服务器');
    }
    if (scope?.cancelled == true) throw const RequestCancelled();
    final abort = Completer<void>();
    void cancel() { if (!abort.isCompleted) abort.complete(); }
    final req = http.AbortableRequest(method,
      endpoint(path, method == 'GET' ? fields : const {}, auth, localOnly), abortTrigger: abort.future);
    if (method == 'POST') req.bodyFields = fields;
    final response = client.send(req).then(http.Response.fromStream);
    final pending = scope == null ? response : Future.any<http.Response>([
      response, scope.abortTrigger.then<http.Response>((_) { cancel(); throw const RequestCancelled(); }),
    ]);
    try {
      return await pending.timeout(timeout ?? readTimeout, onTimeout: () {
        cancel(); throw FormatException('$path 请求超时，可重试；慢书源不会阻塞其他结果');
      });
    } on RequestCancelled { rethrow; }
    on http.RequestAbortedException { throw const RequestCancelled(); }
    on http.ClientException {
      throw FormatException('$path 网络连接失败，请检查服务器地址或网络');
    }
  }

  Future<dynamic> read(String path, [Map<String, String> fields = const {}]) =>
    readWithOptions(path, fields: fields);
  Future<dynamic> readWithOptions(String path, {Map<String, String> fields = const {},
      RequestScope? scope, Duration? timeout}) async {
    var response = await request(path, fields: fields, scope: scope, timeout: timeout);
    if (response.statusCode == 405) {
      response = await request(path, method: 'GET', fields: fields, scope: scope, timeout: timeout);
    }
    return decode(response);
  }

  Future<dynamic> form(String path, Map<String, String> body,
      {bool auth = true}) async {
    final response = await request(path, fields: body, auth: auth);
    return decode(response);
  }

  dynamic decode(http.Response r) {
    if (r.statusCode == 401 || r.statusCode == 403) {
      throw const FormatException('登录已失效或账号无权限，请重新登录');
    }
    if (r.statusCode >= 400) throw FormatException('服务端返回 HTTP ${r.statusCode}');
    dynamic result;
    try { result = jsonDecode(utf8.decode(r.bodyBytes)); }
    catch (_) { throw const FormatException('接口未返回 JSON，请检查服务器地址和 API 路径'); }
    try { return unwrap(result); }
    on FormatException catch (e) {
      if (e.message == 'NEED_LOGIN') {
        throw const FormatException('登录已失效，请重新登录');
      }
      rethrow;
    }
  }

  Future<void> login(String username, String password, {RequestScope? scope,
      bool persistSession = true, void Function(String)? onStatus}) async {
    dynamic result = decode(await request('login', fields: {'username': username,
      'password': password, 'model': '栖页阅读 iOS'}, auth: false, scope: scope));
    if (result is String) { try { result = jsonDecode(result); } catch (_) {} }
    if (result is! Map || result['accessToken'] is! String ||
        (result['accessToken'] as String).isEmpty) {
      throw const FormatException('登录未返回 accessToken');
    }
    if (scope?.cancelled == true) throw const RequestCancelled();
    token = result['accessToken'] as String;
    if (!persistSession) return;
    onStatus?.call('服务器登录成功，正在保存账号…');
    try { await Prefs.setSession(baseUrl, apiPath, username, token!).timeout(const Duration(seconds: 5)); }
    on TimeoutException { throw const FormatException('服务器已登录，但保存账号超时，请重试'); }
  }

  Future<List<Map<String, dynamic>>> paged(String metaPath, String dataPath,
      {Map<String, String> fields = const {}, RequestScope? scope}) async {
    // An empty oldmd5 requests a fresh page snapshot instead of waiting for
    // changes to a snapshot this new client has never downloaded.
    final meta = await readWithOptions(metaPath, fields: {'oldmd5': '', ...fields}, scope: scope);
    if (meta is! Map || meta['page'] == null || meta['md5'] == null) {
      throw const FormatException('分页接口返回格式不兼容');
    }
    final pages = int.tryParse('${meta['page']}');
    if (pages == null || pages < 0 || pages > 2000) throw const FormatException('分页数量异常');
    final rows = <Map<String, dynamic>>[];
    // Fetch nearby pages together so the server's short-lived snapshot does
    // not expire while a large source list is being read one page at a time.
    for (var start = 1; start <= pages; start += 3) {
      final end = (start + 2).clamp(1, pages).toInt();
      final batch = await Future.wait([
        for (var page = start; page <= end; page++)
          readWithOptions(dataPath, fields: {'page': '$page', 'md5': '${meta['md5']}'}, scope: scope),
      ]);
      for (final data in batch) { rows.addAll(unpackList(data)); }
    }
    return rows;
  }

  Future<List<SourceRule>> sources({RequestScope? scope}) async {
    if (guestLocal) return [];
    if(!enableLocalSources){
      final rows=await paged('getBookSourcesPage','getBookSourcesNew',fields:{'st':'1'},scope:scope);
      return {for(final row in rows) if('${row['bookSourceUrl']??row['sourceUrl']??''}'.isNotEmpty) '${row['bookSourceUrl']??row['sourceUrl']}':SourceRule.fromJson(row)}.values.toList();
    }
    final bank = SourceBank(await _owner);
    final web = await _openWeb(sourceRead:true);
    if (web != null) {
      try {
        final rows = await SourceSync.catalog(web, bank);
        unawaited(SourceSync.synchronize(web, bank, rows).whenComplete(web.close));
        return rows;
      } on SessionEnded { web.close(); rethrow; } catch (_) { web.close(); }
    }
    if (localOnly || await bank.policyRevision() != null) return bank.catalog();
    final rows = await paged('getBookSourcesPage', 'getBookSourcesNew', fields: {'st': '1'}, scope: scope);
    final sources = {for (final row in rows) if ('${row['bookSourceUrl'] ?? row['sourceUrl'] ?? ''}'.isNotEmpty)
      '${row['bookSourceUrl'] ?? row['sourceUrl']}': SourceRule.fromJson(row)}.values.toList();
    await bank.saveCatalog(sources);
    return bank.catalog();
  }
  Future<SourceRule?> _authorizedSource(String url, MediaKind kind) async {
    if (!enableLocalSources) return null;
    final bank = SourceBank(await _owner);
    if (await bank.policyRevision() == null) return null;
    final catalog = await bank.catalog();
    var source = catalog.where((item) => item.url == url && item.enabled).firstOrNull;
    if (source == null) {
      // Sync removes rotating credentials from source URLs. Resolve that safe
      // address to the one current, enabled source before applying section ACLs.
      final identity = syncAddress(url);
      final matches = identity.isEmpty ? <SourceRule>[] : catalog
          .where((item) => item.enabled && syncAddress(item.url) == identity).toList();
      if (matches.length == 1) source = matches.single;
    }
    if (source == null || !sourceKinds(source).contains(kind)) {
      throw const QiyeSourceUnavailable('该书源不在当前栏目的可用源中');
    }
    return source;
  }

  Future<SourceRule?> _authorizedWork(Work work, MediaKind kind) async {
    final stableKey = libraryWorkKey(work);
    final source = await _authorizedSource(work.sourceUrl, kind);
    if (source != null && source.url != work.sourceUrl) {
      work.raw['_syncKey'] ??= stableKey;
      work.sourceUrl = source.url;
      work.raw['origin'] = source.url;
      if (work.raw.containsKey('sourceUrl')) work.raw['sourceUrl'] = source.url;
    }
    if (source?.serverCategories == null) return source;
    final blocked = (await AccountPolicy.current()).blocked('book', work.sourceUrl, kind.name);
    final identities = ['_sourceCategoryId', '_sourceCategoryName', 'sourceCategoryId',
      '_sourceCategoryTitle', 'kind'].map((field) => '${work.raw[field] ?? ''}').where((id) => id.isNotEmpty);
    if (identities.any(blocked.contains) || (identities.isEmpty && blocked.contains('__unclassified__'))) {
      throw const QiyeSourceUnavailable('该书源分类已由主账号屏蔽');
    }
    return source;
  }

  bool _managedServerSource(SourceRule? source) =>
    source?.serverCategories != null && source?.raw['executionMode'] == 'server';

  Future<Map<String, dynamic>> _managedWebRequest(String route, Map<String, dynamic> body,
      {Duration timeout = const Duration(seconds: 65), RequestScope? scope}) async {
    final web = await _openWeb(sourceRead: true);
    if (web == null) throw const FormatException('请连接栖页账号服务器后重试');
    return _requestWebCategory(web, route, body, scope, timeout: timeout);
  }

  Future<VideoSourceAdapter?> videoAdapter(String url, {SourceRule? source, RequestScope? scope,
      bool dedicatedSession = false}) async {
    if (!enableLocalSources) return null;
    final selected = source ?? (await SourceBank(await _owner).catalog()).where((s) => s.url == url).firstOrNull;
    if (selected == null || !VideoSourceAdapter.supports(selected)) return null;
    Future<List<String>> Function()? domainResolver;
    if (VideoSourceAdapter.is51ChiguaRule(selected)) {
      domainResolver = () async {
        final web = await _openWeb(sourceRead: true);
        if (web == null) return const <String>[];
        try {
          final data = await web.request('app/drama/domain', query: {'source': selected.url},
            timeout: const Duration(seconds: 18));
          final rows = data['candidates'];
          return <String>[
            if (data['manualBaseUrl'] is String) data['manualBaseUrl'] as String,
            if (data['currentBaseUrl'] is String) data['currentBaseUrl'] as String,
            if (rows is List)
              for (final row in rows.whereType<Map>())
                if (row['url'] is String) row['url'] as String,
          ];
        } finally { web.close(); }
      };
    }
    return VideoSourceAdapter(selected, client, scope: scope,
      scriptSessions: dedicatedSession ? null : _videoScripts, detailSession: _videoDetails, owner: await _owner,
      domainResolver: domainResolver);
  }
  Future<LocalSourceEngine?> localEngine(String url, {SourceRule? source, RequestScope? scope}) async {
    if(!enableLocalSources)return null;
    final bank = SourceBank(await _owner);
    final catalog = await bank.catalog();
    final known=catalog.where((s)=>s.url==url).firstOrNull;
    if (known?.serverCategories != null && known?.raw['executionMode'] == 'server') return null;
    if(known?.enabled==false)throw const FormatException('该书源已停用');
    SourceRule? rule = await bank.rule(url);
    source ??= rule ?? catalog.where((s) => s.url == url).firstOrNull;
    if (source != null && VideoSourceAdapter.supports(source)) return null;
    if (rule == null && !catalog.any((s) => s.url == url) && source?.raw['ruleSearch'] is! Map && source?.raw['ruleToc'] is! Map) return null;
    // Sources not in the device catalog retain the legacy backend API contract.
    if (source == null || await bank.serverOnly(rule ?? source)) return null;
    if (rule == null && (source.raw['ruleSearch'] is Map || source.raw['ruleToc'] is Map)) rule = source;
    if (rule == null) {
      final web = await _openWeb(sourceRead: true);
      if (web == null) throw const FormatException('请先连接服务器同步完整书源规则；完成后可独立使用');
      try { rule = await SourceSync.ensure(web, bank, source); }
      finally { web.close(); }
    }
    if (await bank.serverOnly(rule)) return null;
    return LocalSourceEngine(rule, client, bank, scope: scope);
  }

  Future<List<Work>> bookshelf({RequestScope? scope}) async {
    if (enableLocalSources || localOnly) return DeviceSync(await _owner).shelf();
    final rows = await paged('getBookshelfPage','getBookshelfNew',scope:scope);
    return rows.map(Work.fromJson).toList();
  }

  Future<ReadProgress> resumeProgress(Work work) async {
    final local = await Prefs.progress(work, accountScope: spaceScope);
    if (enableLocalSources || localOnly || work.raw['localLibraryId'] != null) return local;
    final scope = await _owner, web = await _openWeb();
    if (web == null) return local;
    try {
      final rows = unpackList(await web.request('library-state', timeout: const Duration(seconds: 8)));
      final row = rows.where((r) => r['bookUrl'] == work.url && r['origin'] == work.sourceUrl).firstOrNull;
      if (row == null || (row['updatedAt'] as num? ?? 0) <= local.updatedAt) return local;
      final position = row['position'] is Map ? row['position'] as Map : const {};
      final result = ReadProgress(cleared:row['seenPlayback']==false&&row['resetAt']!=null,chapter: (row['index'] as num? ?? 0).toInt(),
        milliseconds: ((row['seconds'] as num? ?? 0) * 1000).round(),
        page: (position['pageIndex'] as num? ?? 0).toInt(),
        updatedAt: (row['updatedAt'] as num? ?? 0).toInt());
      await Prefs.saveProgress(work, result, accountScope: scope, preserveTime: true);
      return result;
    } catch (_) { return local; } finally { web.close(); }
  }

  Future<List<Work>> searchOneSource(String keyword, SourceRule source,
      {int page = 1, Duration? timeout, RequestScope? scope, bool refresh = false, MediaKind? kind,
       void Function(HongguoSearchPage)? onHongguoPage}) async {
    if (!enableLocalSources) return _searchOneSource(keyword, source, page: page,
      timeout: timeout, scope: scope, refresh: refresh, kind: kind);
    await accountTools.load();
    final section = kind ?? classifySource(source);
    if (accountTools.sourceBlocked(accountTools.sourceSection(section), source.url)) return [];
    final current = await _authorizedSource(source.url, section);
    final rows = _managedServerSource(current)
      ? unpackList(await _managedWebRequest('app/search-source', {'sourceUrl': source.url,
          'category': section.name, 'keyword': keyword, 'page': page},
          timeout: timeout ?? readTimeout, scope: scope)).map(Work.fromJson).toList()
      : await _searchOneSource(keyword, current ?? source, page: page, timeout: timeout,
          scope: scope, refresh: refresh, kind: kind, onHongguoPage: onHongguoPage);
    if (scope?.cancelled == true) throw const RequestCancelled();
    await _authorizedSource(source.url, section);
    return rows.where((work) => !accountTools.categoryBlocked(accountTools.sourceSection(section),
      source.url, section.name, ['${work.raw['sourceCategoryId'] ?? ''}',
        '${work.raw['_sourceCategoryTitle'] ?? ''}', '${work.raw['kind'] ?? ''}'])).toList();
  }
  Future<List<Work>> _searchOneSource(String keyword, SourceRule source,
      {int page = 1, Duration? timeout, RequestScope? scope, bool refresh = false, MediaKind? kind,
       void Function(HongguoSearchPage)? onHongguoPage}) async {
    if(enableLocalSources){
      if(scope?.cancelled==true)throw const RequestCancelled();
      final localScope=RequestScope();var expired=false;
      if(scope!=null)unawaited(scope.abortTrigger.then((_)=>localScope.cancel()));
      final deadline=Timer(timeout??readTimeout,(){expired=true;localScope.cancel();});
      try{
        final policy=await AccountPolicy.current();
        if(kind!=null&&!policy.allows(kind.name))return [];
        final video = await videoAdapter(source.url, source: source, scope: localScope);
        if (video != null) return await video.search(keyword, page, onHongguoPage: onHongguoPage);
        final local=await localEngine(source.url,source:source,scope:localScope);
        if(local!=null){
          final rows=await local.search(keyword,page,kind);
          final blocked=policy.blocked('book',source.url,kind?.name??'novel');
          return rows.where((w)=>!blocked.contains('${w.raw['kind']}')&&!(blocked.contains('__unclassified__')&&'${w.raw['kind']??''}'.isEmpty)).toList();
        }
      }on RequestCancelled{if(expired)throw const FormatException('本机书源搜索超时，请重试慢源');rethrow;}
      finally{deadline.cancel();localScope.cancel();}
    }
    final key = jsonEncode([token, source.url, keyword, page, kind?.name]);
    final cached = _searchCache[key];
    if (!refresh && cached != null && DateTime.now().difference(cached.time) < const Duration(minutes: 5)) {
      if (scope?.cancelled == true) throw const RequestCancelled();
      return cached.rows;
    }
    if (scope?.cancelled == true) throw const RequestCancelled();
    final localScope = RequestScope(); var expired = false;
    if (scope != null) unawaited(scope.abortTrigger.then((_) => localScope.cancel()));
    final deadline = Timer(timeout ?? readTimeout, () { expired = true; localScope.cancel(); });
    try {
    final List<Work> rows;
    if (source.isQiyeAggregate && kind != null) {
      final context = await _aggregateContext(source, scope: localScope);
      var title = keyword.replaceFirst(RegExp(r'^[xdtm][:：]', caseSensitive: false), '');
      var platform = _aggregatePlatform(context.vars, context.more, kind);
      if (title.contains('@')) {
        final at = title.indexOf('@');
        final requested = title.substring(at + 1);
        if (requested.isNotEmpty) platform = requested;
        title = title.substring(0, at);
      }
      final force = '${context.more['强制搜索'] ?? ''}';
      final url = context.base.resolve('/search').replace(queryParameters: {
        'title': title, 'tab': kind.label, 'source': platform, 'page': '$page',
        'disabled_sources': force == 'true' || force == '1' ? '1' : '0'});
      rows = await sourceWorks('exploreBook', source, {'bookSourceUrl': source.url,
        'ruleFindUrl': url.toString(), 'page': '$page'}, timeout: timeout, scope: localScope);
    } else {
      rows = await sourceWorks('searchBook', source, {
        'key': keyword, 'bookSourceUrl': source.url, 'page': '$page',
      }, timeout: timeout, scope: localScope);
    }
    if (_searchCache.length >= 100) _searchCache.remove(_searchCache.keys.first);
    _searchCache[key] = (time: DateTime.now(), rows: rows);
    return rows;
    } on RequestCancelled {
      if (expired && scope?.cancelled != true) throw const FormatException('searchBook 请求超时，可重试慢源');
      rethrow;
    } finally { deadline.cancel(); localScope.cancel(); }
  }

  Map<String, dynamic> _sourceObject(dynamic value) {
    for (var i = 0; i < 3 && value is String; i++) {
      try { value = jsonDecode(value); } catch (_) { return {}; }
    }
    return value is Map ? Map<String, dynamic>.from(value) : {};
  }

  Future<({Uri base, Map<String, dynamic> vars, Map<String, dynamic> more})> _aggregateContext(
      SourceRule source, {RequestScope? scope}) async {
    if (scope?.cancelled == true) throw const RequestCancelled();
    final cached = _aggregateCache[source.url];
    if (cached != null && DateTime.now().difference(cached.time) < const Duration(minutes: 5)) {
      return (base: cached.base, vars: cached.vars, more: cached.more);
    }
    final args = {'bookSourceUrl': source.url};
    Future<dynamic> optional(Future<dynamic> result) async {
      try { return await result; } on RequestCancelled { rethrow; } catch (_) { return ''; }
    }
    final responses = await Future.wait([
      optional(readWithOptions('getVariable', fields: args, scope: scope, timeout: const Duration(seconds: 15))),
      optional(readWithOptions('getopenurl', fields: {...args, 'url':
        "<js>typeof BaseUrl === 'function' ? BaseUrl() : (typeof getArguments === 'function' ? getArguments(source.getVariable(), 'server') : '')</js>"},
        scope: scope, timeout: const Duration(seconds: 20))),
    ]);
    final vars = _sourceObject(responses[0]), more = _sourceObject(vars['更多设置']);
    Uri? base;
    for (final candidate in [responses[1], vars['线路'], vars['server'], source.raw['loginUrl'], source.url]) {
      if (candidate is! String) continue;
      final normalized = candidate.replaceAllMapped(RegExp(r'https?://(v[1-7])\.gyks\.cf(?![\w.-])', caseSensitive: false),
        (m) => 'https://${m[1]!.toLowerCase()}.qingtian618.com');
      final parsed = Uri.tryParse(normalized);
      if (parsed != null && ['http', 'https'].contains(parsed.scheme) && parsed.host.isNotEmpty && parsed.userInfo.isEmpty) {
        base = Uri.parse(parsed.origin); break;
      }
    }
    if (base == null) throw const FormatException('未能读取当前账号的聚合书源线路');
    _aggregateCache[source.url] = (time: DateTime.now(), base: base, vars: vars, more: more);
    return (base: base, vars: vars, more: more);
  }
  String _aggregatePlatform(Map<String, dynamic> vars, Map<String, dynamic> more, MediaKind kind) {
    final chosen = more[kind.label];
    final current = '${vars['发现页类型'] ?? more['搜索模式'] ?? vars['media'] ?? '小说'}';
    final currentSource = '${vars['发现页来源'] ?? vars['source'] ?? ''}';
    return chosen is List ? chosen.join(',') : chosen is String && chosen.trim().isNotEmpty ? chosen :
      current == kind.label && currentSource.trim().isNotEmpty ? currentSource : '全部';
  }
  Future<List<ExploreCategory>> _aggregateCategories(SourceRule source, MediaKind kind,
      {RequestScope? scope, bool refresh = false}) async {
    if (refresh) _aggregateCache.remove(source.url);
    final context = await _aggregateContext(source, scope: scope);
    final base = context.base, vars = context.vars, platform = _aggregatePlatform(vars, context.more, kind);
    final args = {'bookSourceUrl': source.url};
    final target = base.resolve('/discovestyle').replace(queryParameters: {
      'source': platform, 'source_type': '${vars['频道'] ?? vars['source_type'] ?? '男频'}', 'tab': kind.label});
    final script = "<js>(function(){var u=${jsonEncode(target.toString())},h={},c='';"
      "try{var m=source.getHeaderMap(true),it=m.keySet().iterator();while(it.hasNext()){var k=String(it.next());h[k]=String(m.get(k))}}catch(e){}"
      "try{c=String(cookie.getCookie(u));if(c&&c!=='null'&&c!=='undefined')h.Cookie=c}catch(e){}"
      "var raw=String(java.ajax(u+','+JSON.stringify({method:'GET',headers:h})));"
      "if(raw.length>2000000)return 'data:;base64,'+java.base64Encode(JSON.stringify({tooLarge:true}));"
      "var d=JSON.parse(raw),items=Array.isArray(d)?d:(d&&Array.isArray(d.data)?d.data:(d&&Array.isArray(d.items)?d.items:null));"
      "return 'data:;base64,'+java.base64Encode(JSON.stringify({items:items}));})()</js>";
    final result = await readWithOptions('getopenurl', fields: {...args, 'url': script},
      scope: scope, timeout: const Duration(seconds: 20));
    final match = RegExp(r'^data:[^,]*;base64,([A-Za-z0-9+/_=-]+)', caseSensitive: false).firstMatch('$result');
    if (match == null || match[1]!.length > 11000000) throw const FormatException('聚合书源没有返回有效分类');
    final payload = _sourceObject(utf8.decode(base64.decode(base64.normalize(match[1]!))));
    if (payload['tooLarge'] == true || payload['items'] is! List) throw const FormatException('聚合书源分类数据无效');
    final categories = parseExploreCategories(payload['items']).where((c) => !c.isHeader &&
      !c.url.startsWith('<js>') && !c.url.startsWith('@js:')).map((c) {
        final url = base.resolve(c.url);
        return ExploreCategory(c.title, url.toString(), kind);
      }).toList();
    if (categories.isEmpty) throw const FormatException('当前栏目没有可用分类');
    return categories;
  }

  Future<List<ExploreCategory>> categories(SourceRule source, {bool refresh = false,
      RequestScope? scope, Duration? timeout, MediaKind? kind}) async {
    if (!enableLocalSources) return _readCategories(source, refresh: refresh,
      scope: scope, timeout: timeout, kind: kind);
    await accountTools.load(); final channel = kind ?? classifySource(source);
    if (accountTools.sourceBlocked(accountTools.sourceSection(channel), source.url)) return [];
    final current = await _authorizedSource(source.url, channel);
    final rows = await _readCategories(current ?? source, refresh: refresh, scope: scope, timeout: timeout, kind: current == null ? kind : channel);
    await _authorizedSource(source.url, channel);
    return rows.where((row) => !accountTools.bookCategoryBlocked(source, channel, row)).toList();
  }
  Future<List<ExploreCategory>> categoriesForManagement(SourceRule source, {required MediaKind kind}) async {
    if (!(await AccountPolicy.current()).canManageChildren) throw const FormatException('子账号没有源管理功能');
    final video = await videoAdapter(source.url, source: source);
    if (video != null) return video.categories(management: true);
    return _readCategories(source, kind: kind, refresh: true);
  }
  Future<List<ExploreCategory>> _readCategories(SourceRule source, {bool refresh = false,
      RequestScope? scope, Duration? timeout, MediaKind? kind}) async {
    final video = await videoAdapter(source.url, source: source, scope: scope, dedicatedSession: scope != null);
    if (scope == null && video != null) return video.categories();
    if (video != null && scope != null) {
      try {
        if (scope.cancelled) throw const RequestCancelled();
        return await scope.waitFor(video.categories(), timeout: timeout ?? const Duration(seconds: 45));
      } finally { video.backend.close(closeClient: false); }
    }
    final local = enableLocalSources ? await localEngine(source.url, source: source, scope: scope) : null;
    if (local != null) {
      final policy=await AccountPolicy.current();
      if(kind!=null&&!policy.allows(kind.name))return [];
      final blocked=policy.blocked('book',source.url,kind?.name??'novel');
      return (await local.categories()).where((c)=>!blocked.contains(c.title)).toList();
    }
    if ((source.isQiyeAggregate || _managedServerSource(source)) && kind != null) {
      final web = enableLocalSources ? await _openWeb(sourceRead: true) : null;
      if (web != null) {
        final data = await _requestWebCategory(web, refresh ? 'discover-refresh' : 'discover', {
          'category': kind.name,
          if (source.serverCategories != null) 'appManaged': true,
          if (refresh) 'sourceUrls': [source.url] else 'sourceUrl': source.url,
        }, scope);
        var items = unpackList(data);
        if (refresh) {
          final entry = items.where((row) => row['sourceUrl'] == source.url).firstOrNull;
          if (entry == null) {
            final failure = unpackList(data['errors']).firstOrNull;
            throw FormatException('${failure?['message'] ?? '当前栏目未返回该书源的分类'}');
          }
          items = unpackList(entry);
        }
        return [
          for (final item in items)
            if (item['id'] is String && (item['id'] as String).isNotEmpty &&
                item['title'] is String && (item['title'] as String).isNotEmpty)
              ExploreCategory(item['title'] as String, '', kind, item['id'] as String),
        ];
      }
      if (_managedServerSource(source)) throw const FormatException('请连接栖页账号服务器后重试');
      return _aggregateCategories(source, kind, scope: scope, refresh: refresh);
    }
    final data = await readWithOptions('getBookSourcesExploreUrl', fields: {
      'bookSourceUrl': source.url, 'need': refresh ? '1' : '0',
    }, scope: scope, timeout: timeout);
    return parseExploreCategories(data);
  }

  Future<List<Work>> explore(SourceRule source, ExploreCategory category, {int page = 1, RequestScope? scope}) async =>
    (await explorePage(source,category,page:page,scope:scope)).items;

  Future<({List<Work> items, bool? hasMore, bool sourcePagination})> explorePage(
      SourceRule source, ExploreCategory category, {int page = 1, RequestScope? scope}) async {
    if (!enableLocalSources) return _readExplorePage(source, category, page: page, scope: scope);
    await accountTools.load(); final kind = category.kind ?? classifySource(source);
    if (accountTools.sourceBlocked(accountTools.sourceSection(kind), source.url) ||
        accountTools.bookCategoryBlocked(source, kind, category)) {
      return (items: <Work>[], hasMore: false, sourcePagination: false);
    }
    final current = await _authorizedSource(source.url, kind);
    final result = await _readExplorePage(current ?? source, category, page: page, scope: scope);
    await _authorizedSource(source.url, kind);
    return (items: result.items.map((work) => Work.fromJson({...work.raw,
      'sourceCategoryId': category.webEntryId ?? category.url, '_sourceCategoryTitle': category.title})).toList(),
      hasMore: result.hasMore, sourcePagination: result.sourcePagination);
  }
  Future<({List<Work> items, bool? hasMore, bool sourcePagination})> _readExplorePage(
      SourceRule source, ExploreCategory category, {int page = 1, RequestScope? scope}) async {
    final video = await videoAdapter(source.url, source: source, scope: scope);
    if (video != null) return video.explore(category, page);
    final local = enableLocalSources ? await localEngine(source.url, source: source, scope: scope) : null;
    if (local != null) {
      final policy=await AccountPolicy.current();
      final blocked=policy.blocked('book',source.url,category.kind?.name??'novel');
      if(blocked.contains(category.title))return (items:<Work>[],hasMore:false,sourcePagination:false);
      return (items:await local.explore(category,page),hasMore:null,sourcePagination:false);
    }
    final kind = category.kind;
    final entryId = category.webEntryId;
    // Cached categories from older App builds have a source URL, but no web ID.
    final unambiguousTitle = category.title != '全部' &&
        source.categories.where((row) => row.kind == kind && row.title == category.title).length <= 1;
    if (enableLocalSources && (source.isQiyeAggregate || _managedServerSource(source)) && kind != null &&
        (entryId != null || unambiguousTitle)) {
      final web = await _openWeb(sourceRead: true);
      if (web != null) {
        final data = await _requestWebCategory(web, 'explore', {
          'sourceUrl': source.url, 'category': kind.name, 'page': page,
          if (source.serverCategories != null) 'appManaged': true,
          'sharedTitle': category.title, if (entryId != null) 'entryId': entryId,
        }, scope);
        final rows=unpackList(data).map((row) => Work.fromJson({...row, 'origin': source.url}))
            .where((work) => work.url.isNotEmpty).toList();
        final hasMore=data['hasMore'];
        return (items:rows,hasMore:hasMore is bool?hasMore:null,sourcePagination:data['sourcePagination']==true);
      }
      if (entryId != null) throw const FormatException('请连接栖页网页服务后重试此分类');
    }
    if (_managedServerSource(source)) throw const FormatException('请刷新当前书源分类后重试');
    final url=Uri.tryParse(category.url);
    final sourcePagination=source.isQiyeAggregate&&(kind==MediaKind.comic||kind==MediaKind.drama)&&
      url!=null&&['http','https'].contains(url.scheme)&&
      RegExp(r'^v[1-7]\.qingtian618\.(?:com|cn)$',caseSensitive:false).hasMatch(url.host)&&
      url.path=='/get_discover'&&url.queryParameters['tab']==kind?.label&&url.queryParameters['page']=='{{page}}';
    final route=sourcePagination?category.url.replaceFirstMapped(
      RegExp(r'([?&]page=)(?:\{\{page\}\}|%7b%7bpage%7d%7d)(?=[&#]|$)',caseSensitive:false),(m)=>'${m[1]}$page'):category.url;
    final rows=await sourceWorks('exploreBook', source, {'bookSourceUrl': source.url,
      'ruleFindUrl': route, 'page': '$page'}, scope: scope,
      timeout: source.isQiyeAggregate ? const Duration(seconds: 45) : null);
    return (items:rows,hasMore:sourcePagination?rows.isNotEmpty:null,sourcePagination:sourcePagination);
  }

  Future<Map<String, dynamic>> _requestWebCategory(QiyeWebBridge web, String route,
      Map<String, dynamic> body, RequestScope? scope, {Duration timeout = const Duration(seconds: 60)}) async {
    try {
      if (scope?.cancelled == true) throw const RequestCancelled();
      final pending = web.request(route, body: body, timeout: timeout);
      if (scope == null) return await pending;
      return await Future.any([
        pending,
        scope.abortTrigger.then<Map<String, dynamic>>((_) => throw const RequestCancelled()),
      ]);
    } finally {
      web.close();
    }
  }

  Future<List<Work>> sourceWorks(String path, SourceRule source, Map<String, String> fields,
      {RequestScope? scope, Duration? timeout}) async {
    List<Map<String, dynamic>> rows;
    try { rows = unpackList(await readWithOptions(path, fields: fields, scope: scope, timeout: timeout)); }
    on FormatException catch (e) {
      // The original server reports a valid zero-result search as a failed
      // JsonResponse. Preserve other failures so users can inspect the source.
      if (e.message.toLowerCase() == 'search is empty') return [];
      rethrow;
    }
    // This endpoint already selects one source. Some sources return an alias
    // in origin; subsequent chapter calls must keep the requested source ID.
    return rows.map((row) => Work.fromJson({...row,
      if (row['origin'] != null) 'returnedOrigin': row['origin'],
      'origin': source.url,
    })).where((work) => work.url.isNotEmpty).toList();
  }

  Future<QiyeWebBridge?> _openWeb({bool sourceRead = false}) async {
    if (spaceScope != null && spaceScope != await Prefs.currentScope()) return null;
    if (localOnly) return sourceRead ? QiyeWebStore.privateSources() : null;
    try { return await (webProvider?.call() ?? QiyeWebStore.current()); }
    catch (_) { return null; }
  }

  Future<List<Chapter>> _webChapterList(QiyeWebBridge web, Work work, MediaKind kind, {bool refresh = false}) async {
    final key = jsonEncode([web.base.toString(), web.session, work.sourceUrl, work.url, kind.name]);
    final cached = _webChapters[key];
    if (!refresh && cached != null && DateTime.now().difference(cached.time) < const Duration(minutes: 3)) return cached.chapters;
    final old = _webChapterInflight[key];
    if (!refresh && old != null) return old;
    late final Future<List<Chapter>> task;
    task = () async {
      final data = await web.request('chapters', body: {'url': work.url, 'origin': work.sourceUrl,
        'name': work.name, 'category': kind.name, 'refresh': refresh,
        'book': {...work.raw, 'bookUrl': work.url, 'origin': work.sourceUrl, 'name': work.name, '_category': kind.name}},
        timeout: const Duration(seconds: 65));
      final rows = unpackList(data);
      final chapters = [for (var i = 0; i < rows.length; i++)
        Chapter.fromJson({...rows[i], '_qiyeWebOrdinal': i}, i)];
      if(identical(_webChapterInflight[key],task))_webChapters[key] = (time: DateTime.now(), chapters: chapters);
      if (_webChapters.length > 20) _webChapters.remove(_webChapters.keys.first);
      return chapters;
    }();
    _webChapterInflight[key] = task;
    try { return await task; }
    finally { if (identical(_webChapterInflight[key], task)) _webChapterInflight.remove(key); }
  }

  Future<String?> workCacheKey(Work work, MediaKind kind, [String part='']) async {
    final owner=spaceScope, identity=workCacheIdentity(work,kind.name);
    if (owner==null || identity==null || work.raw['localLibraryId']!=null) return null;
    final revision=await SourceBank(owner).policyRevision();
    return cacheKey([owner,identity,revision,work.raw['_videoSourceRevision'],part]);
  }

  Future<List<Chapter>?> cachedChapters(Work work, MediaKind kind) async {
    if (kind == MediaKind.drama) return null;
    final key=await workCacheKey(work,kind);
    if (key==null) return null;
    await _authorizedWork(work,kind);
    final saved=await QiyeDiskCache.instance.readJson(CacheBucket.directory,key);
    if (saved==null) return null;
    final rows=unpackList(saved['chapters']);
    return [for (var i=0;i<rows.length;i++) Chapter.fromJson(rows[i],i)];
  }

  Future<List<Chapter>> chapters(Work work, {MediaKind kind = MediaKind.novel}) async {
    final rows=await _fetchChapters(work,kind);
    if (kind == MediaKind.drama) return rows;
    final key=await workCacheKey(work,kind);
    if (key!=null && rows.isNotEmpty && rows.length<=12000) {
      await QiyeDiskCache.instance.writeJson(CacheBucket.directory,key,{
        'chapters':[
          for (final chapter in rows) {
            'index':chapter.index,'title':chapter.title,'isVolume':chapter.isVolume,
            // Cached audio directories contain titles only. The live
            // directory supplies playable URLs and tokens.
            if ((kind==MediaKind.novel || kind==MediaKind.comic) &&
                safeCacheAddress(chapter.url)) 'url':chapter.url,
          },
        ],
      });
    }
    return rows;
  }

  Future<List<Chapter>> _fetchChapters(Work work, MediaKind kind) async {
    final source = await _authorizedWork(work, kind);
    final video = await videoAdapter(work.sourceUrl, source: source);
    if (video != null) return video.chapters(work);
    final local = await localEngine(work.sourceUrl);
    if (local != null) return local.chapters(work);
    final web = await _openWeb(sourceRead: true);
    if (web != null) {
      try { return await _webChapterList(web, work, kind, refresh: kind == MediaKind.drama); }
      on QiyeSourceUnavailable { rethrow; }
      catch (_) { if (_managedServerSource(source)) rethrow; }
      finally { web.close(); }
    }
    if (_managedServerSource(source)) throw const FormatException('请连接栖页账号服务器后重试');
    final fields = {'url': work.url, 'bookSourceUrl': work.sourceUrl, 'bookname': work.name,
      'useReplaceRule': '0', 'needRefresh': kind == MediaKind.drama || kind == MediaKind.audio ? '1' : '0'};
    dynamic data;
    try { data = await readWithOptions('getChapterListNew', fields: fields, timeout: const Duration(seconds: 60)); }
    catch (_) { data = await read('getChapterList', {'url': work.url, 'bookSourceUrl': work.sourceUrl}); }
    final rows = unpackList(data);
    return [for (var i = 0; i < rows.length; i++) Chapter.fromJson(rows[i], i)];
  }

  String _chapterIdentity(Chapter chapter) {
    final match = RegExp(r'^data:[^,]*;base64,([A-Za-z0-9+/_=-]+)', caseSensitive: false).firstMatch(chapter.url.trim());
    if (match != null && match[1]!.length <= 120000) {
      try {
        final value = jsonDecode(utf8.decode(base64.decode(base64.normalize(match[1]!))));
        if (value is Map) {
          final item = '${value['item_id'] ?? ''}', source = '${value['sources'] ?? value['source'] ?? ''}', tab = '${value['tab'] ?? ''}';
          if (item.isNotEmpty && source.isNotEmpty && kindHint(tab) != null) return jsonEncode([item, source, tab]);
        }
      } catch (_) { /* Not an aggregate source identifier. */ }
    }
    final uri = Uri.tryParse(chapter.url);
    return uri != null && ['http', 'https'].contains(uri.scheme) ? uri.toString() : '';
  }

  int _webChapterOffset(List<Chapter> list, Chapter chapter, {bool comic = false}) {
    final ordinal = chapter.raw['_qiyeWebOrdinal'];
    if (ordinal is int && ordinal >= 0 && ordinal < list.length &&
        list[ordinal].url == chapter.url && list[ordinal].title == chapter.title &&
        list[ordinal].index == chapter.index) return ordinal;
    final matches = <int>[for (var i = 0; i < list.length; i++)
      if (chapter.url.isNotEmpty && list[i].url == chapter.url) i];
    if (chapter.url.isEmpty) {
      final identity = <int>[for (var i = 0; i < list.length; i++)
        if (list[i].url.isEmpty && list[i].index == chapter.index && list[i].title == chapter.title) i];
      return identity.length == 1 ? identity.single : -1;
    }
    if (matches.length == 1) return matches.single;
    final narrowed = matches.where((i) => list[i].index == chapter.index && list[i].title == chapter.title).toList();
    if (narrowed.length == 1) return narrowed.single;
    final identity = _chapterIdentity(chapter);
    if (identity.isNotEmpty) {
      final equivalent = <int>[for (var i = 0; i < list.length; i++) if (_chapterIdentity(list[i]) == identity) i];
      if (equivalent.length == 1) return equivalent.single;
    }
    // Signed chapter URLs can change when the comic directory is refreshed.
    // Require both the original index and a non-empty title to agree uniquely.
    if (!comic || chapter.title.trim().isEmpty) return -1;
    final sameChapter = <int>[for (var i = 0; i < list.length; i++)
      if (!list[i].isVolume && list[i].index == chapter.index &&
          list[i].title.trim() == chapter.title.trim()) i];
    return sameChapter.length == 1 ? sameChapter.single : -1;
  }

  Uri _comicBase(Work work, Chapter chapter) {
    for (final raw in [chapter.raw['baseUrl'], chapter.url, work.url, work.sourceUrl]) {
      final uri = Uri.tryParse('$raw');
      if (uri != null && ['http', 'https'].contains(uri.scheme) && uri.host.isNotEmpty) return uri;
    }
    return server;
  }

  List<MediaLink> _directComicLinks(Iterable<MediaLink> links, Uri base) => [
    for (final link in links)
      if (['http', 'https'].contains(link.uri.scheme) && link.uri.host.isNotEmpty &&
          !RegExp(r'/(?:bridge/comic-image|imageDecode)(?:/|$)', caseSensitive: false).hasMatch(link.uri.path))
        MediaLink(link.uri, {
          if (!link.headers.keys.any((key) => key.toLowerCase() == 'referer')) 'Referer': base.toString(),
          ...link.headers,
        }),
  ];

  Future<List<MediaLink>> comicImages(Work work, Chapter chapter) async {
    final key=chapter.url.isEmpty?null:await workCacheKey(work,MediaKind.comic,chapter.url);
    if (key==null) return _fetchComicImages(work,chapter);
    await _authorizedWork(work,MediaKind.comic);
    final saved=await QiyeDiskCache.instance.readJson(CacheBucket.directory,'comic:$key');
    if (saved!=null) {
      final links=unpackList(saved['links']).map((row) {
        final uri=Uri.tryParse('${row['url']}');
        final headers=row['headers'];
        return uri==null || headers is! Map ? null :
            MediaLink(uri,Map<String,String>.from(headers));
      }).nonNulls.toList();
      if (links.isNotEmpty) return links;
    }
    final links=await _fetchComicImages(work,chapter);
    if (links.isNotEmpty && links.every((link)=>!volatileUri(link.uri) && !privateCacheHeaders(link.headers))) {
      await QiyeDiskCache.instance.writeJson(CacheBucket.directory,'comic:$key',{
        'links':links.map((link)=>{'url':link.uri.toString(),'headers':link.headers}).toList(),
      });
    }
    return links;
  }

  Future<List<MediaLink>> _fetchComicImages(Work work, Chapter chapter) async {
    await _authorizedWork(work, MediaKind.comic);
    Object? bridgeError;
    // A standalone legacy backend has no account bridge to look up. Keep it
    // independent of secure-storage/platform calls and read its chapter directly.
    if (enableLocalSources || webProvider != null || token?.isNotEmpty == true) {
      try {
        final links = await comicViaWeb(work, chapter);
        if (links.isNotEmpty) return links;
      } on QiyeSourceUnavailable {
        rethrow;
      } on _ComicChapterMismatch {
        rethrow;
      } catch (error) {
        bridgeError = error;
      }
    }
    // Older servers still expose chapter text even when their image list is a
    // proxy-only response. Parse that text on the device and keep image traffic direct.
    final text = await _content(work, chapter, MediaKind.comic);
    final links = _directComicLinks(parseImages(
      text.replaceAll('baseurl/', server.toString()), base: _comicBase(work, chapter)), _comicBase(work, chapter));
    if (links.isNotEmpty) return links;
    if (bridgeError is FormatException) throw bridgeError;
    throw const FormatException('该章节未解析到可直连的漫画图片，请重试当前章节或检查书源规则');
  }

  Future<List<MediaLink>> comicViaWeb(Work work, Chapter chapter) async {
    await _authorizedWork(work, MediaKind.comic);
    final local = await localEngine(work.sourceUrl);
    if (local != null) {
      final base = _comicBase(work, chapter);
      final links = parseImages(await local.content(work, chapter), base: local.base);
      return _directComicLinks([for(final link in links)
        MediaLink(link.uri,{...await local.mediaHeaders(link.uri),...link.headers})], base);
    }
    final web = await _openWeb(sourceRead: true);
    if (web == null) return [];
    try {
      final list = await _webChapterList(web, work, MediaKind.comic), at = _webChapterOffset(list, chapter, comic: true);
      if (at < 0) throw const _ComicChapterMismatch();
      final data = await web.request('content', body: {'url': work.url, 'origin': work.sourceUrl,
        'name': work.name, 'index': at, 'category': 'comic'}, timeout: const Duration(seconds: 65));
      final rawImages = data['imageUrls'] ?? data['images'] ?? data['urls'] ?? const [];
      final encodedImages = rawImages is String ? rawImages : jsonEncode(rawImages);
      final base = _comicBase(work, list[at]);
      // Relative /bridge/comic-image URLs are rejected before they reach Image.
      final links = _directComicLinks(parseImages(encodedImages, base: base), base);
      if (links.isNotEmpty) return links;
      return _directComicLinks(parseImages('${data['text'] ?? data['content'] ?? ''}', base: base), base);
    } finally { web.close(); }
  }

  Future<String> content(Work work, Chapter chapter) async {
    final kind=parseKind('${work.raw['_category'] ?? ''}') ?? MediaKind.novel;
    final key=kind==MediaKind.novel && chapter.url.isNotEmpty
        ? await workCacheKey(work,kind,chapter.url) : null;
    if (key==null) return _content(work,chapter,kind);
    await _authorizedWork(work,kind);
    final saved=await QiyeDiskCache.instance.readJson(CacheBucket.text,key);
    if (saved?['text'] is String) return const HtmlEscape().convert(saved!['text'] as String);
    final value=await _content(work,chapter,kind);
    if (value.trim().isNotEmpty) {
      // Save text only. Rule variables and playback URLs never enter this cache.
      final text=plainText(value);
      if (text.isNotEmpty) await QiyeDiskCache.instance.writeJson(CacheBucket.text,key,{'text':text});
    }
    return value;
  }

  Future<String> _content(Work work, Chapter chapter, MediaKind section) async {
    final source = await _authorizedWork(work, section);
    final local = await localEngine(work.sourceUrl);
    if (local != null) return local.content(work, chapter);
    if (_managedServerSource(source)) {
      final web = await _openWeb(sourceRead: true);
      if (web == null) throw const FormatException('请连接栖页账号服务器后重试');
      try {
        final list = await _webChapterList(web, work, section);
        final at = _webChapterOffset(list, chapter, comic: section == MediaKind.comic);
        if (at < 0) throw const FormatException('章节已更新，请重新打开目录');
        final data = await web.request('content', body: {'url': work.url, 'origin': work.sourceUrl,
          'name': work.name, 'index': at, 'category': section.name});
        return '${data['text'] ?? ''}';
      } finally { web.close(); }
    }
    final fields = {'url': work.url, 'index': '${chapter.index}', 'bookSourceUrl': work.sourceUrl,
      'bookname': work.name, 'type': '0', 'useReplaceRule': '0'};
    dynamic data;
    try { data = await readWithOptions('getBookContentNew', fields: fields, timeout: const Duration(seconds: 60)); }
    catch (_) { data = await readWithOptions('getBookContent', fields: fields, timeout: const Duration(seconds: 60)); }
    if (data is String) return data;
    if (data is Map) {
      final value = data['text'] ?? data['content'] ?? data['url'];
      if (value is String) return value;
      return jsonEncode(data);
    }
    throw const FormatException('章节内容格式不兼容');
  }

  MediaLink _sourceMediaLink(String value, Chapter chapter) {
    final text = value.trim();
    if (text.isEmpty || !RegExp(r'^(?:https?://|baseurl/|/|\./|\.\./|\{|<)|\.(?:m3u8|mp4|m4v|mov|webm|ts|mp3|m4a|aac|flac|ogg|wav|opus)(?:[?#]|$)',
        caseSensitive: false).hasMatch(text)) {
      throw const FormatException('书源未返回有效媒体链接');
    }
    final base = text.startsWith('baseurl/') ? server :
      chapter.url.startsWith('http') ? Uri.parse(chapter.url) : server;
    final link = parseMediaLink(text, base: base);
    if (RegExp(r'/(?:player|watch)(?:/|$)', caseSensitive: false).hasMatch(link.uri.path)) {
      throw const FormatException('书源返回播放页面，尚未解析出媒体链接');
    }
    if (link.uri.origin == server.origin && link.uri.path.startsWith(server.path) && token != null) {
      return MediaLink(link.uri.replace(queryParameters: {...link.uri.queryParameters, 'accessToken': token!}), link.headers);
    }
    return link;
  }

  String _mediaContent(dynamic value) {
    if (value is String) return value;
    if (value is Map) {
      if (value['headers'] is Map || value['header'] is Map) return jsonEncode(value);
      final selected = value['text'] ?? value['content'] ?? value['url'];
      return selected is String ? selected : jsonEncode(value);
    }
    return '';
  }

  Future<void> checkMediaAccess(Work work, MediaKind kind) async {
    await _authorizedWork(work, kind);
  }

  Future<MediaLink> media(Work work, Chapter chapter, {MediaKind kind = MediaKind.drama, bool prepare = false, bool refresh = false}) async {
    final source = await _authorizedWork(work, kind);
    final video = await videoAdapter(work.sourceUrl, source: source);
    if (video != null) return video.media(work, chapter, prepare: prepare, refresh: refresh);
    final local = await localEngine(work.sourceUrl);
    if (local != null) {
      final hasContentRule='${local.section('ruleContent')['content'] ?? ''}'.trim().isNotEmpty;
      var selected=chapter;
      if(refresh){
        final chapters=await local.chapters(work);
        final at=_webChapterOffset(chapters,chapter);
        if(at<0)throw const FormatException('刷新后未找到同一集，请重新打开目录');
        selected=chapters[at];
      }
      final value = hasContentRule || selected.resourceUrl.isEmpty ? await local.content(work, selected) : selected.resourceUrl;
      final parsed=parseMediaLink(value,base:Uri.parse(selected.url));
      return DirectMediaResolver(client).resolve(value, base: Uri.parse(selected.url), kind: kind, headers: {...await local.mediaHeaders(parsed.uri),...parsed.headers}, explicit: true);
    }
    // Some engines put the direct stream in the chapter listing. Reuse it
    // without fetching a second document; ordinary chapter pages still go
    // through the original rule engine.
    String value = refresh ? '' : chapter.resourceUrl;
    String? webIssue;
    if (value.isEmpty && !refresh) {
      for (final key in ['playUrl', 'videoUrl', 'audioUrl', 'play_url', 'video_url', 'media', 'url']) {        final candidate = '${chapter.raw[key] ?? ''}'.trim();
        if (RegExp(r'\.(?:m3u8|mp4|m4v|mov|mp3|m4a|aac|flac|ogg|wav)(?:[?#]|$)|/(?:video|audio)/(?:cached|cache|stream)/', caseSensitive: false).hasMatch(candidate)) {
          value = candidate; break;
        }
      }
    }
    if (value.isNotEmpty) {
      try {
        final link = _sourceMediaLink(value, chapter);
        final now = DateTime.now();
        if (kind == MediaKind.drama && !refresh && value == chapter.resourceUrl &&
            !_managedServerSource(source) && directMediaUri(link.uri, kind) &&
            link.uri.origin != server.origin && !link.uri.path.contains('/bridge/media') &&
            mediaLinkFresh(link, now, now)) {
          return link;
        }
      } catch (_) {
        // A watch/player page is not itself a playable link, but it can still
        // be parsed on the device if the web resolver is unavailable.
        final page = Uri.tryParse(value.trim());
        if (page == null || !['http', 'https'].contains(page.scheme) || page.host.isEmpty ||
            !RegExp(r'/(?:player|watch)(?:/|$)', caseSensitive: false).hasMatch(page.path)) value = '';
      }
    }
    if ((kind == MediaKind.drama || kind == MediaKind.audio || value.isEmpty) && work.sourceUrl.isNotEmpty && work.url.isNotEmpty) {
      final web = await _openWeb(sourceRead: true);
      if (web != null) {
        try {
          final list = await _webChapterList(web, work, kind, refresh: refresh);
          final at = _webChapterOffset(list, chapter);
          if (at >= 0) {
            final data = await web.request('content', body: {'url': work.url, 'origin': work.sourceUrl,
              'name': work.name, 'index': at, 'type': 1, 'category': kind.name, 'prepare': prepare, 'refresh': refresh},
              timeout: const Duration(seconds: 90));
            final sources = data['mediaSources'] is List ? data['mediaSources'] as List : const [];
            for (final candidate in [...sources, data['mediaResourceUrl'], data['text']]) {
              if (candidate is! String || candidate.trim().isEmpty) continue;
              if (!RegExp(r'^(?:https?://|/|\{|<)', caseSensitive: false).hasMatch(candidate.trim())) continue;
              try {
                var link = parseMediaLink(candidate, base: web.base);
                final isRelay = link.uri.origin == web.base.origin &&
                  (link.uri.path.startsWith('/bridge/media') || link.uri.path.startsWith(web.base.resolve('bridge/media').path));
                if (kind == MediaKind.drama && isRelay) continue;
                final isResolved = sources.contains(candidate) || candidate == data['mediaResourceUrl'];
                final looksLikePage = RegExp(r'/(?:player|watch)(?:/|$)|\.(?:html?|php)$',
                  caseSensitive: false).hasMatch(link.uri.path);
                if (kind == MediaKind.drama && !directMediaUri(link.uri, kind) && (!isResolved || looksLikePage)) {
                  link = await DirectMediaResolver(client).resolve(candidate, base: web.base, kind: kind);
                }
                return MediaLink(link.uri, {...link.headers, if (isRelay) 'Cookie': 'qy_sid=${web.session}'});
              } catch (_) { /* Try the next candidate. */ }
            }
            final recovery = data['recovery'];
            final code = recovery is Map ? '${recovery['status'] ?? ''}' : '';
            webIssue = RegExp(r'^[A-Z_]{1,60}$').hasMatch(code) ? code : 'NO_DIRECT_LINK';
          } else {
            webIssue = 'CHAPTER_MISMATCH';
          }
        } on QiyeSourceUnavailable { rethrow; }
        catch (_) { webIssue = 'WEB_REQUEST_FAILED'; }
        finally { web.close(); }
      }
    }
    if (_managedServerSource(source) && value.isEmpty) {
      throw FormatException('账号服务器未解析出可用播放地址${webIssue == null ? '' : '（$webIssue）'}');
    }
    if (kind == MediaKind.audio && _requiredAudioVoices.contains('${work.sourceUrl}|${work.url}')) {
      throw const FormatException('音色已更新，音频获取失败，请重试当前章节');
    }
    if (value.isEmpty) {
      dynamic data;
      final fields = {'url': work.url, 'index': '${chapter.index}', 'bookSourceUrl': work.sourceUrl,
        'bookname': work.name, 'type': '1', 'useReplaceRule': '0'};
      try { data = await readWithOptions('getBookContentNew', fields: fields, timeout: const Duration(seconds: 60)); }
      catch (_) { data = await readWithOptions('getBookContent', fields: fields, timeout: const Duration(seconds: 60)); }
      value = _mediaContent(data);
    }
    Future<MediaLink> resolveOnDevice(String raw, Chapter ch) async {
      if (raw.trim().startsWith('baseurl/')) return _sourceMediaLink(raw, ch);
      final base = ch.url.startsWith('http') ? Uri.parse(ch.url) : server;
      return DirectMediaResolver(client).resolve(raw, base: base, kind: kind,
        explicit: raw == ch.resourceUrl && raw.isNotEmpty);
    }
    try { return await resolveOnDevice(value, chapter); }
    on FormatException catch (first) {
      // Match the same chapter after refreshing the source's directory; never
      // substitute a different episode based on its position or title alone.
      try {
        final data = await readWithOptions('getChapterListNew', fields: {'url': work.url,
          'bookSourceUrl': work.sourceUrl, 'bookname': work.name, 'useReplaceRule': '0', 'needRefresh': '1'},
          timeout: const Duration(seconds: 60));
        final rows = unpackList(data);
        final chapters = [for (var i = 0; i < rows.length; i++) Chapter.fromJson(rows[i], i)];
        final at = _webChapterOffset(chapters, chapter);
        if (at < 0) throw first;
        final refreshed = chapters[at];
        if (refreshed.resourceUrl.isNotEmpty) {
          try { return await resolveOnDevice(refreshed.resourceUrl, refreshed); } catch (_) {}
        }
        final content = await readWithOptions('getBookContentNew', fields: {'url': work.url,
          'index': '${refreshed.index}', 'bookSourceUrl': work.sourceUrl, 'bookname': work.name,
          'type': '1', 'useReplaceRule': '0'}, timeout: const Duration(seconds: 60));
        return await resolveOnDevice(_mediaContent(content), refreshed);
      } catch (_) {
        if (kind == MediaKind.drama && webIssue != null) {
          throw FormatException('短剧取址失败 [$webIssue]，请重试或切换线路');
        }
        throw first;
      }
    }
  }

  Uri imageUri(String raw) {
    var value = raw.trim();
    if (value.startsWith('baseurl/')) value = value.substring(8);
    final uri = server.resolve(value);
    if (uri.origin == server.origin && uri.path.startsWith(server.path) && token != null) {
      return uri.replace(queryParameters: {...uri.queryParameters, 'accessToken': token!});
    }
    return uri;
  }

  Uri? posterUri(String raw) {
    if (raw.trim().isEmpty) return null;
    try { return imageUri(raw); } on FormatException { return null; }
  }

  Future<void> saveBook(Work work) async {
    if (enableLocalSources || localOnly) {
      await DeviceSync(await _owner).saveBook(work);
      return;
    }
    await form('saveBook', {
      for (final field in work.raw.entries)
        if (field.value != null && field.value is! Map && field.value is! List)
          field.key: '${field.value}',
      'bookUrl': work.url, 'origin': work.sourceUrl, 'name': work.name,
      'useReplaceRule': '0',
    });
  }

  Future<List<String>> importSources(String json, {MediaKind? channel, String? filePath}) async {
    if (channel == MediaKind.drama && !enableLocalSources) {
      throw const FormatException('请先启用本机书源后导入短剧源');
    }
    if (channel == MediaKind.drama) {
      if (!(await AccountPolicy.current()).canManageChildren) throw const FormatException('子账号没有源管理功能');
      final owner = await _owner;
      final imported = await parseDramaImport(json, client, filePath: filePath, owner: owner);
      if (imported.isEmpty) throw const FormatException('没有可导入的短剧源');
      if (owner != await Prefs.currentScope()) throw const FormatException('账号已切换，请重新导入');
      return accountTools.importDramaSources(imported, owner: owner);
    }
    final decoded = jsonDecode(json);
    if (decoded is! List || decoded.isEmpty || decoded.any((e) =>
        e is! Map || e['bookSourceUrl'] == null)) {
      throw const FormatException('请粘贴有效的书源 JSON 数组');
    }
    if(enableLocalSources){
      final policy=await AccountPolicy.current();
      if(!policy.canManageChildren)throw const FormatException('子账号请使用主账号分配的书源');
      final bank=SourceBank(await _owner),saved=await bank.catalog();
      final imports=[for(final item in decoded)
        SourceRule.fromJson({...Map<String,dynamic>.from(item),'localOnly':true})];
      await bank.saveCatalog({for(final source in [...saved,...imports])source.url:source}.values.toList());
      if (!localOnly) unawaited(client.post(endpoint('saveBookSources'),headers:{'Content-Type':'application/json'},body:jsonEncode(decoded)).timeout(const Duration(seconds:30)).catchError((Object _)=>http.Response('',503)));
      return decoded.map((row) => '${row['bookSourceUrl']}').toList();
    }
    final response = await receive('saveBookSources',
      client.post(endpoint('saveBookSources'),
        headers: {'Content-Type': 'application/json'}, body: jsonEncode(decoded)),
      const Duration(seconds: 60));
    decode(response);
    return decoded.map((row) => '${row['bookSourceUrl']}').toList();
  }

  Future<Map<String, dynamic>> audioVoices(Work work) async {
    if (await localEngine(work.sourceUrl) != null) return {'switchable':false,'items':[]};
    final key = '${work.sourceUrl}|${work.url}';
    if (_voiceCache.containsKey(key)) return _voiceCache[key]!;
    if (_voicePending.containsKey(key)) return _voicePending[key]!;
    final task = () async {
      final web = await _openWeb();
      if (web == null) throw const FormatException('请先登录账号以读取音色');
      try {
        final value = await web.request('audio-voices', body: {'origin': work.sourceUrl, 'url': work.url, 'book': work.raw});
        _voiceCache[key] = value; return value;
      } finally { web.close(); }
    }();
    _voicePending[key] = task;
    try { return await task; } finally { _voicePending.remove(key); }
  }
  Future<void> selectAudioVoice(Work work, String voice) async {
    final web = await _openWeb();
    if (web == null) throw const FormatException('登录状态已失效，请重新登录');
    try {
      await web.request('audio-voice', body: {'origin': work.sourceUrl, 'url': work.url, 'book': work.raw, 'voice': voice});
      final key = '${work.sourceUrl}|${work.url}';
      _requiredAudioVoices.add(key);
      if (_voiceCache.containsKey(key)) _voiceCache[key] = {..._voiceCache[key]!, 'selected': voice};
    }
    finally { web.close(); }
  }

  Future<void> syncProgress(Work work, Chapter chapter, double fraction,
      {MediaKind? kind, Duration position = Duration.zero, Duration duration = Duration.zero, int page = 0}) async {
    if (localOnly || work.raw['localLibraryId'] != null) return;
    if (enableLocalSources) {
      final category = kind ?? parseKind('${work.raw['_category']}') ??
          (work.type == 1 ? MediaKind.audio : work.type == 2 ? MediaKind.comic : MediaKind.novel);
      final sync = DeviceSync(await _owner);
      final at=DeviceSync.mutationTime();
      await sync.saveProgress(work,{
        'updatedAt':at,'writer':_progressWriter,'sequence':++_progressSequence,
        'chapter':chapter.index,'chapterKey':syncAddress(chapter.url),'chapterTitle':chapter.title,
        'milliseconds':position.inMilliseconds,'seconds':position.inMilliseconds/1000,
        'duration':duration.inMilliseconds/1000,'cleared':false,
        if (category==MediaKind.novel) 'position':{'kind':'novel','textOffset':0,'pageIndex':page,'scrollRatio':fraction.clamp(0.0,1.0)},
        if (category==MediaKind.comic) 'position':{'kind':'comic','imageIndex':0,'imageFraction':0,'sizes':[],'scrollRatio':fraction.clamp(0.0,1.0)},
      },at,syncRecord:true);
      return;
    }
    final sequence = ++_progressSequence,capturedAt=DateTime.now().millisecondsSinceEpoch;
    final category = kind ?? parseKind('${work.raw['_category']}') ?? (work.type == 1 ? MediaKind.audio : work.type == 2 ? MediaKind.comic : MediaKind.novel);
    final web = await _openWeb();
    if (web != null) {
      try {
        await web.request('library-state', body: {'bookUrl': work.url, 'origin': work.sourceUrl,
          'book': work.raw, 'name': work.name, 'category': category.name, 'mode': 'progress',
          'updatedAt': capturedAt,'writer': _progressWriter, 'sequence': sequence,
          'index': chapter.index, 'chapterKey': chapter.url, 'chapterTitle': chapter.title,
          'seconds': position.inMilliseconds / 1000, 'duration': duration.inMilliseconds / 1000,
          if (category == MediaKind.novel) 'position': {'kind': 'novel', 'textOffset': 0,
            'pageIndex': page, 'scrollRatio': fraction.clamp(0.0, 1.0)}});
      } finally { web.close(); }
    }
    await form('saveBookProgress', {'url': work.url, 'index': '${chapter.index}',
      'title': chapter.title, 'pos': '${fraction.clamp(0.0, 1.0)}', 'isnew': '1'});
  }
  Future<void> health({RequestScope? scope}) async {
    decode(await request('getUserInfo', method: 'GET', scope: scope));
  }
  void close() { for (final session in _videoScripts.values) { session.close(); } _videoScripts.clear(); _videoDetails.clear(); client.close(); }
}

class Prefs {
  static const defaultServer = 'https://xs.minyue.de5.net:99/';
  static const defaultApiPath = 'api/5';
  static const vault = FlutterSecureStorage();
  static const _guestKey = 'qiye_guest_session_v1';
  static const _serverLoginKey = 'qiye_server_login_completed_v1';

  static Future<bool> localAccessUnlocked() async {
    final store = await SharedPreferences.getInstance();
    if (store.getBool(_serverLoginKey) == true) return true;
    // Migrate an existing session without requiring the server during upgrade.
    final user = store.getString('user_${scope(defaultServer, defaultApiPath)}');
    if (user == null || user.trim().isEmpty ||
        (await token(defaultServer, defaultApiPath))?.isNotEmpty != true) {
      return false;
    }
    return store.setBool(_serverLoginKey, true);
  }

  static Future<bool> guest() async => PrivacySpace.instance.guest =
      (await SharedPreferences.getInstance()).getBool(_guestKey) == true &&
      await localAccessUnlocked();
  static Future<void> setGuest(bool enabled) async {
    if (enabled && !await localAccessUnlocked()) {
      throw const FormatException('请先成功登录一次账号');
    }
    final store = await SharedPreferences.getInstance();
    if (!await store.setBool(_guestKey, enabled)) {
      throw const FormatException('无法保存访客登录状态');
    }
    PrivacySpace.instance.guest = enabled;
    PrivacySpace.instance.select(null);
  }
  static String scope(String server, String apiPath, [String user = '']) =>
      base64Url.encode(utf8.encode('$server|$apiPath|$user'));
  static Future<String> server() async => defaultServer;
  static Future<String> apiPath() async => defaultApiPath;
  static Future<String> username(String server, String apiPath) async =>
      (await SharedPreferences.getInstance()).getString('user_${scope(server, apiPath)}') ?? '';
  static Future<String?> token(String server, String apiPath) =>
      vault.read(key: 'token_${scope(server, apiPath)}');
  static Future<void> setServer(String server, String path) async {
    final p = await SharedPreferences.getInstance();
    await p.setString('server_url', server);
    await p.setString('api_path', path);
    await p.remove('cookie');
  }
  static Future<void> setSession(String server, String path, String user, String token) async {
    await vault.write(key: 'token_${scope(server, path)}', value: token);
    final store = await SharedPreferences.getInstance();
    if (!await store.setString('user_${scope(server, path)}', user) ||
        !await store.setBool(_serverLoginKey, true)) {
      throw const FormatException('无法保存登录状态');
    }
  }
  static Future<void> logout(String server, String path) async {
    PrivacySpace.instance.select(null);
    await vault.delete(key: 'token_${scope(server, path)}');
    await (await SharedPreferences.getInstance()).remove('user_${scope(server, path)}');
  }
  static Future<String> currentScope() async {
    final space = PrivacySpace.instance.owner;
    final account = await accountScope();
    return space == account ? '$account${PrivacySpace.suffix}' : account;
  }
  static Future<String> accountScope() async =>
    await guest() ? PrivacySpace.guestScope : await signedInScope();
  static Future<String> signedInScope() async {
    final s = await server(), a = await apiPath();
    return scope(s, a, await username(s, a));
  }
  static Future<List<Map<String,dynamic>>> history({String? scope}) async =>
      (await DeviceSync(scope ?? await currentScope()).books('history')).map((work) => {
        'url':work.url,'source':work.sourceUrl,'kind':work.raw['_category'],
        'time':work.raw['_lastSeen'],'work':work.raw,
      }).toList();
  static Future<void> recordHistory(Work work, MediaKind kind) async =>
      DeviceSync(await currentScope()).record(work,kind.name);
  static Future<bool> oldestFirst(String list) async =>
      DeviceSync(await currentScope()).oldest(list);
  static Future<void> setOldestFirst(String list, bool oldest) async =>
      DeviceSync(await currentScope()).setOldest(list,oldest);
  static Future<Map<String, String>> defaultSources(String accountScope) async {
    final prefs = await SharedPreferences.getInstance();
    return {for (final kind in MediaKind.values)
      if (prefs.getString('qiye_default_${accountScope}_${kind.name}') != null)
        kind.name: prefs.getString('qiye_default_${accountScope}_${kind.name}')!};
  }
  static Future<void> saveDefaultSource(String accountScope, MediaKind kind, String source) async {
    await (await SharedPreferences.getInstance()).setString('qiye_default_${accountScope}_${kind.name}', source);
  }
  static Future<Map<String, String>> overrides() async {
    final p = await SharedPreferences.getInstance();
    try { return Map<String, String>.from(jsonDecode(
      p.getString('sources_${await currentScope()}') ?? '{}')); }
    catch (_) { return {}; }
  }
  static Future<void> setOverrides(Map<String, String> map) async =>
      (await SharedPreferences.getInstance()).setString(
        'sources_${await currentScope()}', jsonEncode(map));
  static Future<Map<String, dynamic>> categoryCache(String accountScope) async {
    try { return Map<String, dynamic>.from(jsonDecode((await SharedPreferences.getInstance())
      .getString('categories_$accountScope') ?? '{}')); }
    catch (_) { return {}; }
  }
  static Future<void> saveCategoryCache(String accountScope, Map<String, dynamic> cache) async =>
    (await SharedPreferences.getInstance()).setString('categories_$accountScope', jsonEncode(cache));
  static Future<Map<String, dynamic>> snapshot(String accountScope) => jsonMap('snapshot_$accountScope');
  static Future<Map<String, dynamic>> searchStats(String accountScope) => jsonMap('search_stats_$accountScope');
  static Future<Map<String, dynamic>> jsonMap(String key) async {
    try { return Map<String, dynamic>.from(jsonDecode((await SharedPreferences.getInstance()).getString(key) ?? '{}')); }
    catch (_) { return {}; }
  }
  static Future<void> saveSnapshot(String accountScope, List<SourceRule> sources, List<Work>? legacyShelf,
      {bool fresh = true}) async => (await SharedPreferences.getInstance()).setString('snapshot_$accountScope',
        jsonEncode({'time': fresh ? DateTime.now().millisecondsSinceEpoch : 0,
          'sources': sources.map((s) => s.toSummaryJson()).toList(),
          if (legacyShelf!=null) 'shelf': legacyShelf.map((w) => w.raw).toList()}));
  static Future<void> saveSearchStats(String accountScope, Map<String, dynamic> stats) async =>
    (await SharedPreferences.getInstance()).setString('search_stats_$accountScope', jsonEncode(stats));
  static String _progressScope(Work work, String scope) =>
      work.raw['localLibraryId'] != null && !PrivacySpace.isLocalOnly(scope) ? 'local-device' : scope;

  static Future<ReadProgress> progress(Work work, {String? accountScope}) async {
    final scope = _progressScope(work,accountScope ?? await currentScope()), sync = DeviceSync(scope);
    var saved = await sync.progress(work);
    final legacy = await jsonMap('progress_${scope}_${work.sourceUrl}_${work.url}');
    final legacyTime=DeviceSync.time(legacy['updatedAt']);
    if (legacy.isNotEmpty && (saved==null || legacyTime>LibraryDatabase.progressTime(saved,DeviceSync.time(saved['updatedAt'])))) {
      await sync.saveProgress(work,legacy,legacyTime,syncRecord:true);
      saved=await sync.progress(work);
    }
    if (saved != null) {
      if (!saved.containsKey('index')) return ReadProgress.fromJson(saved);
      final position = saved['position'] as Map? ?? {};
      return ReadProgress(
        cleared:saved['seenPlayback']==false && saved['resetAt']!=null,
        chapter:DeviceSync.time(saved['index']),
        milliseconds:((saved['seconds'] as num? ?? 0)*1000).round(),
        page:DeviceSync.time(position['pageIndex'] ?? position['imageIndex']),
        scroll:((position['textOffset'] ?? position['imageFraction']) as num?)?.toDouble() ?? 0,
        scrollRatio:(position['scrollRatio'] as num?)?.toDouble(),
        updatedAt:LibraryDatabase.progressTime(saved,DeviceSync.time(saved['updatedAt'])),
      );
    }
    return const ReadProgress();
  }
  static Future<void> saveProgress(Work work, ReadProgress progress,
      {required String accountScope, bool preserveTime = false}) async {
    final scope = _progressScope(work,accountScope);
    final at = preserveTime ? progress.updatedAt : DeviceSync.now();
    await DeviceSync(scope).saveProgress(work,{...progress.toJson(),'updatedAt':at,
      'writer':'app-${at.toRadixString(36)}','sequence':at},at,
      notify:progress.cleared,syncRecord:true);
  }
}
