import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'account_policy.dart';
import 'film_backend.dart';
import 'models.dart';
import 'sorani_account.dart';
import 'request_scope.dart';
import 'video_script_runtime.dart';
import 'video_catalog_contract.dart';
import 'video_source_import.dart';
import 'source_bank.dart';
import 'backend.dart' show Prefs;

typedef HongguoSearchPage = ({int lastPage, String? issue});

/// Verified directories live only in this API session, never on disk. Sharing
/// this across adapters avoids fetching detail again between listing and play.
class VideoDetailSession {
  final _saved = <String, ({DateTime time, FilmMovie movie})>{};
  final _pending = <String, Future<FilmMovie>>{};

  Future<FilmMovie> load(String key, Future<FilmMovie> Function() fetch,
      {bool refresh = false}) async {
    final saved = _saved[key];
    if (!refresh && saved != null &&
        DateTime.now().difference(saved.time) < const Duration(minutes: 2)) {
      return saved.movie;
    }
    final pending = _pending[key];
    if (pending != null) return pending;
    if (refresh) _saved.remove(key);
    final job = fetch();
    _pending[key] = job;
    try {
      final movie = await job;
      if (identical(_pending[key], job)) {
        _saved.remove(key);
        _saved[key] = (time: DateTime.now(), movie: movie);
        while (_saved.length > 4) { _saved.remove(_saved.keys.first); }
      }
      return movie;
    } finally {
      if (identical(_pending[key], job)) _pending.remove(key);
    }
  }

  void clear() { _saved.clear(); _pending.clear(); }
}

List<Chapter> videoPlaybackChapters(List<Chapter> chapters, Chapter selected) {
  final lane = selected.raw['_videoLane'];
  return lane is String ? chapters.where((chapter) => chapter.raw['_videoLane'] == lane).toList() : chapters;
}

/// Video APIs and local scripts share the existing favorite/progress flows.
/// Their identity is separate from reading rules, even at the same API URL.
class VideoSourceAdapter {
  final SourceRule rule;
  final FilmBackend backend;
  final FilmSource source;
  final VideoDetailSession details;
  final String owner;
  final Future<List<String>> Function()? domainResolver;
  VideoSourceAdapter(this.rule, http.Client client, {RequestScope? scope, Map<String, VideoScriptSession>? scriptSessions,
      VideoDetailSession? detailSession, this.owner = '', this.domainResolver})
    : source = FilmSource.fromJson({...Map<String, dynamic>.from(rule.raw['videoSource']), 'webId': rule.url})!,
      details = detailSession ?? VideoDetailSession(),
      backend = FilmBackend(client: client, localOnly: true, sourceSection: 'drama', requestScope: scope, scriptSessions: scriptSessions);
  static bool supports(SourceRule rule) => rule.raw['channelScope'] == 'drama' && rule.raw['videoSource'] is Map;
  static bool is51ChiguaRule(SourceRule rule) {
    if (!supports(rule)) return false;
    final video = rule.raw['videoSource'] as Map;
    final script = video['script'] is Map ? video['script'] as Map : const {};
    final identity = '${rule.name} ${video['name'] ?? ''} ${video['api'] ?? ''} ${script['api'] ?? ''}';
    return RegExp(r'51\s*吃瓜|51chigua', caseSensitive: false).hasMatch(identity);
  }
  static bool isHongguoRule(SourceRule rule) {
    if (!supports(rule)) return false;
    try {
      final source = FilmSource.fromJson(rule.raw['videoSource']);
      return source != null && FilmBackend.isPackagedHongguo(source);
    } on FormatException { return false; }
  }
  static String workId(Work item) {
    final id = '${item.raw['_videoId'] ?? ''}'.trim();
    return id.isNotEmpty ? id : Uri.tryParse(item.url)?.queryParameters['ids'] ?? '';
  }
  static SourceRule asRule(FilmSource source) => SourceRule.fromJson({
    'bookSourceName': source.name, 'bookSourceUrl': 'qiye-video:${source.url}',
    'channelScope': 'drama', 'localOnly': true, 'videoSource': source.toJson(),
  });
  static SourceRule asManagedRule(FilmSource source, String id) => SourceRule.fromJson({
    'bookSourceName': source.name, 'bookSourceUrl': id, 'bookSourceGroup': 'App 短剧脚本',
    'channelScope': 'drama', 'accountSource': true, 'bookSourceCategories': ['drama'],
    'executionMode': 'local', 'videoSource': source.toJson(),
  });
  Future<void> authorize() async {
    if (!rule.enabled || !(await AccountPolicy.current()).allows('drama')) {
      throw const FormatException('当前短剧源不可用');
    }
    final bank = SourceBank(await Prefs.currentScope());
    if (await bank.serverManagedAccount() &&
        !(await bank.catalog()).any((s) => s.enabled && s.url == rule.url &&
          s.serverCategories?.contains(MediaKind.drama) == true)) {
      throw const FormatException('该短剧源已由后台撤销授权，请同步源列表');
    }
  }
  String _baseUrlFromExt() {
    final ext = source.script['ext'];
    if (ext is Map) return '${ext['baseUrl'] ?? ''}';
    if (ext is String && ext.trimLeft().startsWith('{')) {
      try {
        final value = jsonDecode(ext);
        if (value is Map) return '${value['baseUrl'] ?? ''}';
      } catch (_) {}
    }
    return '${source.script['baseUrl'] ?? ''}';
  }
  void _setBaseUrl(String value) {
    final raw = source.script['ext'];
    Map<String, dynamic> ext = {};
    if (raw is Map) ext = Map<String, dynamic>.from(raw);
    else if (raw is String && raw.trimLeft().startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) ext = Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    ext['baseUrl'] = value;
    source.script['ext'] = ext;
  }
  Future<List<String>> domainCandidates() => _domainCandidates();

  Future<List<String>> _domainCandidates() async {
    final values = <String>[];
    final seen = <String>{};
    void add(String raw) {
      final uri = Uri.tryParse(raw.trim());
      if (uri == null || uri.scheme != 'https' || !uri.host.contains('.') || uri.hasPort ||
          uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
          RegExp(r'^[\d.]+$|\.(localhost|local|internal|invalid)$').hasMatch(uri.host)) return;
      final value = uri.origin;
      if (seen.add(value)) values.add(value);
    }
    try {
      for (final value in await domainResolver?.call() ?? const <String>[]) {
        add(value);
      }
    } on RequestCancelled {
      rethrow;
    } catch (_) { /* Offline, try the bundled address. */ }
    final fallback = _baseUrlFromExt();
    if (fallback.isNotEmpty) add(fallback);
    return values;
  }
  Future<T> _withDomainCandidates<T>(Future<T> Function() action) async {
    if (domainResolver == null) return action();
    final original = _baseUrlFromExt();
    final candidates = await _domainCandidates();
    if (candidates.isEmpty) return action();
    Object? lastError;
    StackTrace? lastStack;
    final clock = Stopwatch()..start();
    for (final candidate in candidates) {
      if (lastError != null && clock.elapsed > const Duration(seconds: 24)) break;
      _setBaseUrl(candidate);
      try {
        final result = await action();
        return result;
      } on RequestCancelled {
        rethrow;
      } catch (error, stack) {
        if (RegExp(r'\bHTTP\s*(401|402|403|429|451)\b|撤销授权|账号已退出|无权访问').hasMatch('$error')) rethrow;
        lastError = error;
        lastStack = stack;
      }
    }
    if (original.isNotEmpty) _setBaseUrl(original);
    if (lastError != null) Error.throwWithStackTrace(lastError, lastStack!);
    return action();
  }
  Work work(FilmMovie movie) {
    final chigua = is51ChiguaRule(rule);
    return Work.fromJson({
      'name': movie.name, 'bookUrl': source.url.replace(queryParameters: {
        ...source.url.queryParameters, 'ac': 'detail', 'ids': movie.id,
      }).toString(), 'origin': rule.url, 'coverUrl': movie.cover, 'intro': movie.intro,
      'latestChapterTitle': movie.remarks, '_category': 'drama', '_videoId': movie.id,
      if (chigua) '_is51Chigua': true,
      if (chigua) '_videoSourceBaseUrl': _baseUrlFromExt(),
      if (chigua && movie.articleUrl != null) '_chiguaArticleUrl': movie.articleUrl,
      if (rule.videoModuleId == 'sorani') '_videoModuleId': 'sorani',
      if (rule.videoModuleId == 'beabox') '_videoModuleId': 'beabox',
      if (movie.coverFallbacks.isNotEmpty)
        '_posterFallbacks': movie.coverFallbacks.map((url) => url.toString()).toList(),
      if (source.packageRevision != null) '_videoSourceRevision': source.packageRevision,
      'sourceCategoryId': movie.typeId, '_sourceCategoryId': movie.typeId,
    });
  }
  Future<List<Work>> search(String query, int page, {void Function(HongguoSearchPage)? onHongguoPage}) async {
    await authorize();
    final result = await _withDomainCandidates(() => backend.browse(source, query.isEmpty
      ? VideoCatalogRequest.recommendations(page) : VideoCatalogRequest.search(query, page)));
    if (query.isNotEmpty && FilmBackend.isPackagedHongguo(source)) {
      onHongguoPage?.call((lastPage: result.pages, issue: result.searchPageIssue));
    }
    return result.movies.map(work).toList();
  }
  Future<List<ExploreCategory>> categories({bool management = false}) async {
    await authorize();
    final rows = await _withDomainCandidates(() => management
      ? backend.categoriesForManagement(source) : backend.categories(source));
    return rows.entries.map((e) => ExploreCategory(e.value,
      source.url.replace(queryParameters: {...source.url.queryParameters, 't': e.key}).toString(), MediaKind.drama)).toList();
  }
  Future<({List<Work> items, bool? hasMore, bool sourcePagination})> explore(ExploreCategory category, int page) async {
    await authorize();
    final id = Uri.parse(category.url).queryParameters['t'] ?? '';
    final result = await _withDomainCandidates(() => backend.browse(source,
      id.isEmpty ? VideoCatalogRequest.recommendations(page) : VideoCatalogRequest.category(id, page)));
    return (items: result.movies.map(work).toList(), hasMore: page < result.pages && (FilmBackend.isPackagedHongguo(source) || result.movies.isNotEmpty),
      sourcePagination: true);
  }
  Future<FilmMovie> _detailOnCurrentDomain(Work item, {bool refresh = false}) async {
    final id = workId(item);
    if (id.isEmpty) throw const FormatException('短剧作品标识缺失');
    if (item.sourceUrl != rule.url) throw const FormatException('短剧来源不一致，请重新打开作品');
    final key = sha256.convert(utf8.encode(jsonEncode([
      owner, rule.url, rule.raw['videoSource'], _baseUrlFromExt(), id, item.name,
    ]))).toString();
    return details.load(key, () async {
      final rows = (await backend.browse(source, VideoCatalogRequest.detail(id))).movies
        .where((movie)=>movie.matchesIdentity(id,item.name)).toList();
      if (rows.length != 1) throw const FormatException('当前源未返回同一部短剧的详情');
      return rows.single;
    }, refresh: refresh);
  }
  Future<FilmMovie> detail(Work item, {bool refresh = false}) async {
    await authorize();
    return _withDomainCandidates(() => _detailOnCurrentDomain(item, refresh: refresh));
  }
  String? _episodeId(FilmMovie movie, FilmEpisode episode) {
    if(rule.videoModuleId!='sorani')return null;
    final task=jsonDecode(episode.token);
    return task is Map?SoraniAccount.episodeId(movie.id,task):null;
  }
  Future<List<Chapter>> chapters(Work item) async {
    final movie = await detail(item, refresh: true), out = <Chapter>[];
    for (final lane in movie.lanes) {
      for (final episode in lane.episodes) {
        out.add(Chapter.fromJson({'title': movie.lanes.length > 1 ? '${lane.name} · ${episode.title}' : episode.title,
          'url': episode.uri.toString(), '_videoLane': lane.name, '_videoEpisode': episode.title,
          '_videoWorkId': movie.id,
          if(rule.videoModuleId=='sorani') '_soraniEpisode': _episodeId(movie,episode),
          if(rule.videoModuleId=='sorani') '_soraniManaged': jsonDecode(episode.token)['soraniManaged']==true,
          }, out.length));
      }
    }
    return out;
  }
  Future<MediaLink> media(Work item, Chapter chapter, {bool prepare = false, bool refresh = false}) async {
    await authorize();
    return _withDomainCandidates(() async {
      final movie = await _detailOnCurrentDomain(item, refresh: refresh);
      if (chapter.raw['_videoWorkId'] != null && chapter.raw['_videoWorkId'] != movie.id) {
        throw const FormatException('分集与当前作品不一致，请重新打开目录');
      }
      final lanes = movie.lanes.where((line) => line.name == chapter.raw['_videoLane']).toList();
      if (lanes.length != 1) throw const FormatException('播放线路已变化，请重新打开目录');
      final eid=chapter.raw['_soraniEpisode'];
      final episodes = lanes.single.episodes.where((e) => rule.videoModuleId=='sorani' && eid is String
          ? _episodeId(movie,e)==eid : e.title == chapter.raw['_videoEpisode']).toList();
      if (episodes.length != 1) throw const FormatException('剧集已变化，请重新打开目录');
      return backend.resolveEpisode(source, movie, movie.lanes.indexOf(lanes.single),
        lanes.single.episodes.indexOf(episodes.single), prepare: prepare);
    });
  }
}

/// Reading-rule JSON, API endpoints and TVBox HTTP subscriptions can coexist.
Future<List<SourceRule>> parseDramaImport(String input, http.Client client,
    {String? filePath, String? owner}) async {
  final importer = VideoSourceImporter(client, null, owner: owner, includeReadingRules: true);
  final report = filePath == null ? await importer.parse(input) : await importer.parseFile(filePath);
  final sources = [
    for (final row in report.readingRules) SourceRule.fromJson({
      ...row, 'channelScope': 'drama', 'localOnly': true,
    }),
    ...report.sources.map(VideoSourceAdapter.asRule),
  ];
  if (sources.isEmpty) throw const FormatException('此配置只有直播源，请在直播栏目导入');
  return sources;
}
