import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:http/http.dart' as http;
import 'package:openhongguo/openhongguo.dart' as hongguo;
import 'package:path_provider/path_provider.dart';

import 'danmaku.dart';
import 'hongguo_recovery.dart';
import 'hongguo_switch.dart';
import 'hongguo_search_related.dart';
import 'hongguo_source_policy.dart';
import 'models.dart';
import 'request_scope.dart';
import 'video_catalog_contract.dart';
import 'video_playback_resolver.dart' show OfficialVideoEpisode;

class _HongguoSearchSession {
  var expires = DateTime.now().add(const Duration(minutes: 3));
  final pages = <int, Future<_HongguoSearchPage>>{};

  Future<_HongguoSearchPage> read(
    int page,
    Future<_HongguoSearchPage> Function(int, _HongguoSearchPage?) fetch,
  ) async {
    final stored = pages[page];
    if (stored != null) return stored;
    final request = () async {
      final previous = page == 1 ? null : await read(page - 1, fetch);
      if (previous != null && !previous.hasMore) return _HongguoSearchPage.empty;
      return fetch(page, previous);
    }();
    pages[page] = request;
    try {
      return await request;
    } catch (_) {
      if (identical(pages[page], request)) pages.remove(page);
      rethrow;
    }
  }
}

typedef _HongguoCursor = ({String? value, Set<String> visited});
const _HongguoCursor _firstHongguoCursor = (value: null, visited: <String>{});

class _HongguoSearchPage {
  const _HongguoSearchPage(this.cards, this.seen, this.drama, this.combined, [this.warning]);
  final String? warning;
  static const empty = _HongguoSearchPage([], {}, null, null);
  final List<Map<String, String>> cards;
  final Set<String> seen;
  final _HongguoCursor? drama, combined;
  bool get hasMore => drama != null || combined != null;
}

typedef _HongguoCategoryPage = ({
  List<Map<String, String>> cards,
  Set<String> seen,
  String cursor,
});

typedef _HongguoSearchBatch = ({
  List<hongguo.SeriesSummary> items,
  _HongguoCursor? next,
  Object? error,
});

typedef _HongguoSeries = ({hongguo.Series? series, List<hongguo.Episode> episodes});

/// A validated official episode link. Resolution and media transfer run on the
/// device, with the temporary MP4 owned by its playback controller.
class HongguoEpisodeLink extends MediaLink {
  HongguoEpisodeLink(Uri episode, {this.policy = const {}, this.standby, this.standbyRevision, this.plan}) : super(episode, const {});
  final StandbyMedia? standby;
  final String? standbyRevision;
  final HongguoSwitchPlan? plan;
  final Map<String, dynamic> policy;
}

class HongguoStandbyEpisode extends OfficialVideoEpisode {
  const HongguoStandbyEpisode(Uri url, Map<String, dynamic> policy, this.resolveStandby, this.revision, {this.plan})
      : super(url, null, policy);
  final StandbyMedia resolveStandby;
  final String? revision;
  final HongguoSwitchPlan? plan;
}

class HongguoPlaybackFailure extends OfficialVideoEpisode {
  const HongguoPlaybackFailure(Uri url, this.code, String message, {this.diagnostics = const {}})
    : super(url, message);

  final String code;
  final Map<String, Object?> diagnostics;
}

class _PreparationFailure implements Exception {
  const _PreparationFailure(this.code, this.message, {this.diagnostics = const {}});
  final String code;
  final String message;
  final Map<String, Object?> diagnostics;
}

class HongguoPlayback {
  static const _maxBytes = 96 * 1024 * 1024; // Per file, streamed to temporary disk.
  static const _preferredResolution = 720;
  static final _modelRequests = HongguoRequestPool<hongguo.PlaybackResult>();
  static Future<hongguo.OpenhongguoClient>? _client;
  static Future<hongguo.OpenhongguoClient>? _auxiliaryClient;
  static bool get supported => Platform.isIOS || Platform.isAndroid;
  static Future<hongguo.OpenhongguoClient> catalogClient() => _openClient();

  static int _resolution(hongguo.VideoStream stream) {
    if (stream.width > 0 && stream.height > 0)
      return math.min(stream.width, stream.height);
    return int.tryParse(
          RegExp(r'^(\d{3,4})p$').firstMatch(stream.definition)?.group(1) ?? '',
        ) ??
        0;
  }

  static bool _isVvc(hongguo.VideoStream stream) {
    final codec = stream.codec.toLowerCase().replaceAll('.', '').replaceAll('-', '');
    return codec.contains('h266') || codec.contains('vvc') ||
        codec.contains('bytevc2') || codec.contains('bvc2');
  }

  static int _codecRank(hongguo.VideoStream stream) {
    final codec = stream.codec.toLowerCase().replaceAll('.', '').replaceAll('-', '');
    if (codec.contains('h264') || codec.contains('avc')) return 0;
    if (codec.contains('h265') || codec.contains('hevc') || codec.contains('hev1') ||
        codec.contains('hvc1') || codec.contains('bytevc1')) return 1;
    if (_isVvc(stream)) return 4;
    return codec.isEmpty ? 2 : 3;
  }

  static int _compareStreams(hongguo.VideoStream a, hongguo.VideoStream b) {
    final codec = _codecRank(a).compareTo(_codecRank(b));
    if (codec != 0) return codec;
    final first = _resolution(a), second = _resolution(b);
    final distance = (first - _preferredResolution).abs().compareTo(
      (second - _preferredResolution).abs(),
    );
    if (distance != 0) return distance;
    if (first != second) return second.compareTo(first);
    final rate = b.bitrate.compareTo(a.bitrate);
    return rate != 0 ? rate : a.size.compareTo(b.size);
  }

  static List<hongguo.VideoStream> _usableStreams(hongguo.Playback playback) =>
      playback.streams.where((stream) => !stream.dash &&
        (Platform.isAndroid || !stream.hls) && !_isVvc(stream) && _mediaUri(stream.url) != null).toList();

  static Future<hongguo.OpenhongguoClient> _openClient() async {
    final pending = _client ??= () async {
      Directory support;
      try {
        support = await getApplicationSupportDirectory();
      } catch (_) {
        support = Directory.systemTemp;
      }
      final directory = Directory('${support.path}/openhongguo-74532');
      await directory.create(recursive: true);
      return hongguo.OpenhongguoClient.create(hongguo.ClientOptions(
        profilePath: '${directory.path}/anonymous-device.json',
        retryAttempts: 2,
        deviceResets: 1,
        device: const hongguo.Device(
          brand: 'Redmi',
          model: '25053RT47C',
          osVersion: '16',
          osApi: 36,
          build: 'BP2A.250605.031.A3',
          resolution: '1280*2772',
          dpi: 520,
          channel: 'update_64',
        ),
      ));
    }();
    try {
      return await pending;
    } catch (_) {
      if (identical(_client, pending)) _client = null;
      rethrow;
    }
  }

  // A second, independently registered device profile is used only when the
  // primary profile is offered VVC/H.266, which the embedded iOS/Android
  // decoders in the supported devices cannot reliably play. The alternate
  // profile negotiates a compatible H.265/H.264 representation; it does not
  // change the selected episode or use an external player.
  static Future<hongguo.OpenhongguoClient> _openAuxiliaryClient() async {
    final pending = _auxiliaryClient ??= () async {
      Directory support;
      try {
        support = await getApplicationSupportDirectory();
      } catch (_) {
        support = Directory.systemTemp;
      }
      final directory = Directory('${support.path}/openhongguo-auxiliary');
      await directory.create(recursive: true);
      return hongguo.OpenhongguoClient.create(hongguo.ClientOptions(
        profilePath: '${directory.path}/anonymous-device.json',
        retryAttempts: 2,
        deviceResets: 1,
        device: const hongguo.Device(
          brand: 'Xiaomi',
          model: '2211133C',
          osVersion: '13',
          osApi: 33,
          build: 'TKQ1.221114.001',
          resolution: '1080*2400',
          dpi: 420,
          channel: 'xiaomi_8662_64',
        ),
      ));
    }();
    try {
      return await pending;
    } catch (_) {
      if (identical(_auxiliaryClient, pending)) _auxiliaryClient = null;
      rethrow;
    }
  }

  static final _idPattern = RegExp(r'^\d{4,25}$');

  static Uri? danmakuUri(String series, String episode) {
    if (!_idPattern.hasMatch(series) || !_idPattern.hasMatch(episode)) return null;
    return Uri.https('hongguoduanju.com', '/player/$series/$episode');
  }

  static Future<DanmakuWindow> loadDanmaku(Uri episode, int duration, int start, String cursor) async {
    final parts = episode.pathSegments;
    if (parts.length != 3 || episode != danmakuUri(parts[1], parts[2])) {
      throw const FormatException('红果弹幕分集标识无效');
    }
    final client = await _openClient().timeout(const Duration(seconds: 5));
    final data = await client.listDanmakuWindow(
      seriesId: parts[1], episodeId: parts[2], durationMs: duration,
      startMs: start, cursor: cursor,
    ).timeout(const Duration(seconds: 8));
    return (
      items: [
        if (data['items'] is List)
          for (final item in (data['items'] as List).whereType<Map>())
            if (item['time_ms'] is int && item['text'] is String)
              (timeMs: item['time_ms'] as int, text: item['text'] as String),
      ],
      nextMs: data['next_ms'] is int ? data['next_ms'] as int : 0,
      hasMore: data['has_more'] == true,
      cursor: data['cursor'] is String ? data['cursor'] as String : '',
    );
  }

  static final _searchSessions = <String, _HongguoSearchSession>{};
  static void invalidateSearch(String query,{int fromPage=1}) {
    if(fromPage<=1){_searchSessions.remove(query.trim());return;}
    _searchSessions[query.trim()]?.pages.removeWhere((number,_)=>number>=fromPage);
  }

  static String _cover(String value) {
    final raw = value.trim();
    final uri = _mediaUri(raw.startsWith('//') ? 'https:$raw' : raw);
    if (uri == null) return '';
    final expiry = int.tryParse(uri.queryParameters['x-expires'] ?? '');
    if (expiry != null && expiry * 1000 <= DateTime.now().millisecondsSinceEpoch) return '';
    return uri.toString();
  }

  static Map<String, String> _searchCard(String id, String title, String cover,
      String description, int episodes, String category) => {
    'vod_id': id,
    'vod_name': title.trim(),
    'vod_pic': _cover(cover),
    'vod_content': description,
    'vod_remarks': episodes > 0 ? '共${episodes}集' : '',
    'type_id': category,
  };

  static const _categoryGenres = {
    'real-drama': 'short_play',
    'comic-drama': 'comic_series',
    'ai-drama': 'ai_series',
  };

  // The imported public source uses slugs. Resolve those labels to the
  // current native panel's IDs, which can differ by genre and change upstream.
  static const _categoryLabels = {
    'romance': '爱情', 'period': '年代', 'comeback': '逆袭', 'legend': '传奇',
    'growth': '成长', 'family': '家庭', 'clan': '家族', 'cute-kids': '萌宝',
    'suspense': '悬疑', 'thriller': '惊悚', 'horror': '恐怖', 'supernatural': '志怪',
    'costume': '古装', 'fantasy': '玄幻', 'wonder': '奇幻', 'urban': '都市',
    'youth': '青春', 'comedy': '喜剧', 'sci-fi': '科幻', 'disaster': '灾难',
    'action-adventure': '动作冒险', 'war': '战争', 'variety': '综艺',
    'drama': '剧情', 'creative': '脑洞', 'apocalypse': '末世',
    'wealthy-family': '豪门', 'adventure': '冒险',
  };

  static final _categorySessions = <String, ({
    DateTime expires,
    Map<int, Future<_HongguoCategoryPage?>> pages,
  })>{};

  static Future<Map<String, dynamic>?> androidCategoryCatalog(
    String route, int page,
  ) async {
    final parts = route.split('/');
    final genre = _categoryGenres[parts.first];
    final label = parts.length == 2 ? _categoryLabels[parts.last] : null;
    if (genre == null || parts.length > 1 && label == null || page < 1 || page > 1000) {
      return null;
    }
    final now = DateTime.now();
    _categorySessions.removeWhere((_, value) => !value.expires.isAfter(now));
    if (!_categorySessions.containsKey(route) && _categorySessions.length >= 12) {
      _categorySessions.remove(_categorySessions.keys.first);
    }
    final pages = _categorySessions[route]?.pages ?? <int, Future<_HongguoCategoryPage?>>{};
    _categorySessions[route] = (expires: now.add(const Duration(minutes: 3)), pages: pages);

    Future<_HongguoCategoryPage?> read(int number) async {
      final cached = pages[number];
      if (cached != null) return cached;
      final pending = () async {
        final previous = number == 1 ? null : await read(number - 1);
        if (number > 1 && previous == null) return null;
        if (previous?.cursor == '') return (cards: <Map<String, String>>[], seen: previous!.seen, cursor: '');
        try {
          final sdk = await _openClient().timeout(const Duration(seconds: 4));
          final selections = <String, List<String>>{'genre': [genre]};
          if (previous == null && label != null) {
            final panel = await sdk.shortFilterPanel(genre).timeout(const Duration(seconds: 5));
            final matches = [
              for (final row in panel)
                if (row.key.startsWith('category_dim_'))
                  for (final option in row.options)
                    if (option.name.trim() == label && option.value.isNotEmpty)
                      (key: row.key, value: option.value),
            ];
            // A missing or ambiguous topic must not turn into an unfiltered list.
            if (matches.length != 1) return null;
            selections[matches.single.key] = [matches.single.value];
          }
          final result = await sdk.shortFilter(hongguo.ShortFilterQuery(
            selections: previous == null ? selections : null,
            cursor: previous?.cursor,
          )).timeout(const Duration(seconds: 7));
          final seen = {...?previous?.seen};
          final cards = [
            for (final item in result.items)
              if (_idPattern.hasMatch(item.id) && item.title.trim().isNotEmpty && seen.add(item.id))
                _searchCard(item.id, item.title, item.coverUrl,
                    item.description, item.episodeCount, route),
          ];
          return (
            cards: cards, seen: seen,
            cursor: result.hasMore && result.cursor != previous?.cursor
                ? result.cursor : '',
          );
        } catch (_) {
          // Keep all pages of a browse session on the same data source.
          if (number == 1) return null;
          throw const VideoSourceFailure.response('红果分类下一页暂时无法加载，请重试');
        }
      }();
      pages[number] = pending;
      try {
        return await pending;
      } catch (_) {
        if (identical(pages[number], pending)) pages.remove(number);
        rethrow;
      }
    }

    final result = await read(page);
    if (result == null) return null;
    return androidCategoryCovers({
      'list': result.cards,
      'pagecount': result.cursor.isEmpty ? page : page + 1,
    });
  }

  static Future<Map<String, dynamic>> androidCategoryCovers(Map<String, dynamic> catalog) async {
    final rows = catalog['list'];
    if (rows is! List) return catalog;
    final missing = rows.whereType<Map>()
        .where((row) => _cover('${row['vod_pic'] ?? ''}').isEmpty)
        .map((row) => '${row['vod_id'] ?? ''}').where(_idPattern.hasMatch).toSet().take(18).toSet();
    if (missing.isEmpty) return catalog;
    try {
      final sdk = await _openClient().timeout(const Duration(seconds: 4));
      final details = await sdk.getSeriesBatch(missing.toList()).timeout(const Duration(seconds: 5));
      final covers = {
        for (final detail in details)
          if (detail.series case final series? when missing.contains(series.id))
            series.id: _cover(series.coverUrl),
      };
      return {
        ...catalog,
        'list': [
          for (final row in rows)
            if (row case final Map card when _cover('${card['vod_pic'] ?? ''}').isEmpty &&
                covers['${card['vod_id']}']?.isNotEmpty == true)
              {...card, 'vod_pic': covers['${card['vod_id']}']}
            else
              row,
        ],
      };
    } catch (_) {
      return catalog;
    }
  }

  static Future<List<Map<String, String>>> _searchNames(
      http.Client transport, String query) async {
    try {
      final url = Uri.https('hongguoduanju.com', '/incent_resource/suggestion',
        {'app_id': '8662', 'query': query, 'count': '50'});
      final response = await transport.get(url, headers: {
        'Accept': 'application/json', 'Referer': 'https://hongguoduanju.com/',
      }).timeout(const Duration(seconds: 4));
      if (response.statusCode != 200 || response.bodyBytes.length > 512 * 1024) return [];
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! Map) return [];
      final payload = json['data'];
      final rows = json['suggest_list'] ?? (payload is Map ? payload['suggest_list'] : null);
      if (rows is! List) return [];
      return [
        for (final row in rows.whereType<Map>())
          if (row['video_data'] case final Map drama when row['word_type'] == 'short_play_name')
            _searchCard('${drama['series_id_str'] ?? drama['series_id'] ?? ''}',
              '${drama['series_title'] ?? drama['series_name'] ?? row['name'] ?? ''}',
              '${drama['series_cover'] ?? ''}', '${drama['series_intro'] ?? ''}',
              int.tryParse('${drama['episode_cnt']}') ?? 0, '${drama['category_name'] ?? ''}'),
      ];
    } catch (_) { return []; }
  }

  static Future<Map<String, dynamic>> publicSearchCatalog(
    String query, int page, http.Client transport, {RequestScope? scope}
  ) async {
    if (scope?.cancelled == true) throw const RequestCancelled();
    final abort = RequestScope();
    final deadline = Timer(const Duration(seconds: 7), abort.cancel);
    if (scope != null) unawaited(scope.abortTrigger.then((_) => abort.cancel()));
    const host = 'hongguoduanju.com';
    final url = Uri.https(host, '/api/search/result', {
      'aid': '8662', 'query': query, 'page': '$page',
    });
    final request = http.AbortableRequest('GET', url, abortTrigger: abort.abortTrigger)
      ..followRedirects = false
      ..headers.addAll({
        'Accept': 'application/json',
        'Accept-Language': 'zh-CN,zh;q=0.9',
        'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120 Safari/537.36',
        'Referer': 'https://$host/search/${Uri.encodeComponent(query)}',
      });
    try {
      final response = await transport.send(request);
      if (response.statusCode != 200) {
        unawaited(response.stream.listen(null).cancel());
        throw VideoSourceFailure.http(response.statusCode);
      }
      final bytes = <int>[];
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > 2 * 1024 * 1024) {
          throw const VideoSourceFailure.response('红果官网搜索响应过大');
        }
        bytes.addAll(chunk);
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bytes).replaceAllMapped(
          RegExp(r'"(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?'),
          (match) {
            final token = match[0]!;
            return token.length >= 16 && _idPattern.hasMatch(token) ? '"$token"' : token;
          },
        ));
      } on FormatException {
        throw const VideoSourceFailure.response('红果官网未返回 JSON 搜索结果');
      }
      final data = decoded is Map && decoded['searchList'] is! List
        ? decoded['data'] : decoded;
      if (data is! Map || data['searchList'] is! List) {
        throw const VideoSourceFailure.response('红果官网未返回作品列表');
      }
      final actual = int.tryParse('${data['pageNum']}');
      if (actual != page) {
        throw VideoSourceFailure.response(actual == null
          ? '红果官网没有返回页码' : '红果官网返回了第 $actual 页');
      }
      final total = int.tryParse('${data['totalPages']}');
      final hasMore = data['hasMore'];
      if ((total == null || total < 0) && hasMore is! bool) {
        throw const VideoSourceFailure.response('红果官网没有返回分页信息');
      }
      String first(Iterable<Object?> values) => values.whereType<String>()
          .map((value) => value.trim()).firstWhere((value) => value.isNotEmpty, orElse: () => '');
      final rows = data['searchList'] as List;
      final cards = <String, Map<String, String>>{};
      for (final row in rows.whereType<Map>()) {
        final drama = row['video_data'] is Map ? row['video_data'] as Map : row;
        final id = [drama['series_id_str'], drama['series_id'], row['series_id_str'],
          row['series_id'], drama['keyword'], row['keyword']].map((value) => '$value')
          .firstWhere(_idPattern.hasMatch, orElse: () => '');
        final title = first([drama['series_title'], drama['series_name'], drama['title'],
          row['series_name'], row['name']]);
        if (id.isEmpty || title.isEmpty) continue;
        var cover = first([drama['series_cover'], drama['cover'], row['series_cover']]);
        if (cover.startsWith('/') && !cover.startsWith('//')) cover = 'https://$host$cover';
        final card = _searchCard(id, title, cover,
          first([drama['series_intro'], drama['video_desc'], row['series_intro']]),
          int.tryParse('${drama['episode_cnt'] ?? row['episode_cnt']}') ?? 0,
          first([drama['category_name'], drama['categoryName'], '短剧']));
        final remark = first([drama['episode_right_text'], row['episode_right_text']]);
        if (remark.isNotEmpty) card['vod_remarks'] = remark;
        cards.putIfAbsent(id, () => card);
      }
      if (rows.isNotEmpty && cards.isEmpty) {
        throw const VideoSourceFailure.response('红果官网作品缺少有效的 ID 或标题');
      }
      final last = math.max(total ?? 0, page + (hasMore == true ? 1 : 0));
      return {'list': cards.values.toList(), 'pagecount': math.min(last, 1000)};
    } on http.RequestAbortedException {
      if (scope?.cancelled == true) throw const RequestCancelled();
      throw const VideoSourceFailure.response('红果官网搜索请求超时');
    } finally {
      deadline.cancel();
      abort.cancel();
    }
  }

  static Future<Map<String, dynamic>> searchCatalog(String query, int page, http.Client transport) async {
    query = query.trim();
    if (query.isEmpty || page < 1 || page > 50) return {'list': [], 'pagecount': page};
    _searchSessions.removeWhere((_, session) => session.expires.isBefore(DateTime.now()));
    if (_searchSessions.length >= 16 && !_searchSessions.containsKey(query)) {
      _searchSessions.remove(_searchSessions.keys.first);
    }
    final session = _searchSessions.putIfAbsent(query, _HongguoSearchSession.new);
    session.expires = DateTime.now().add(const Duration(minutes: 3));
    final watch = Stopwatch()..start();
    final result = await session.read(page, (number, previous) => _searchPage(query, number, previous, transport, watch));
    return {'list': result.cards, 'pagecount': result.hasMore && page < 50 ? page + 1 : page,
      if(result.warning!=null)'searchWarning':result.warning};
  }

  static Map<String, dynamic> mergeSearchCatalogs(
    Map<String, dynamic>? publicPage, Map<String, dynamic>? nativePage, int page,
  ) {
    final cards = <String, Map<String, dynamic>>{};
    var lastPage = page;
    for (final result in [publicPage, nativePage]) {
      if (result == null) continue;
      lastPage = math.max(lastPage, int.tryParse('${result['pagecount'] ?? ''}') ?? page);
      final rows = result['list'] ?? result['items'];
      if (rows is! List) continue;
      for (final row in rows.whereType<Map>()) {
        final id = '${row['vod_id'] ?? row['id'] ?? ''}';
        if (!_idPattern.hasMatch(id)) continue;
        final card = cards.putIfAbsent(id, () => Map<String, dynamic>.from(row));
        for (final field in const ['vod_name', 'vod_pic', 'vod_content', 'vod_remarks', 'type_id']) {
          if ('${card[field] ?? ''}'.trim().isEmpty && row[field] != null) card[field] = row[field];
        }
      }
    }
    return {...?publicPage, 'list': cards.values.toList(), 'pagecount': lastPage};
  }

  static Future<_HongguoSearchBatch> _searchBatch(
    hongguo.OpenhongguoClient sdk, String query, String tab, _HongguoCursor? cursor,
    Set<String> seen, Stopwatch watch,
  ) async {
    const empty = <hongguo.SeriesSummary>[];
    for (var attempt = 0; cursor != null && attempt < 3; attempt++) {
      final current = cursor;
      final remaining = const Duration(seconds: 8) - watch.elapsed;
      if (remaining <= Duration.zero) return (items: empty, next: current, error: TimeoutException('红果搜索超时'));
      try {
        final result = await sdk.search(query, hongguo.SearchOptions(
          tab: tab, pageSize: 20, cursor: current.value,
          filters: tab == '综合' ? const [hongguo.SearchFilter.shortPlay,
            hongguo.SearchFilter.comic, hongguo.SearchFilter.aiComic] : null,
        )).timeout(remaining);
        final visited = {...current.visited, if (current.value case final value?) value};
        cursor = result.hasMore && result.cursor.isNotEmpty && !visited.contains(result.cursor)
          ? (value: result.cursor, visited: visited) : null;
        if (result.items.any((row) => _idPattern.hasMatch(row.id) &&
            row.title.trim().isNotEmpty && !seen.contains(row.id))) {
          return (items: result.items, next: cursor, error: null);
        }
      } on hongguo.OpenhongguoException catch (error) {
        if (error.code == hongguo.ErrorCode.endOfList) { cursor = null; break; }
        if (error.code == hongguo.ErrorCode.anonymousLimited) return (items: empty, next: null, error: error);
        return (items: empty, next: current, error: error);
      } catch (error) {
        return (items: empty, next: current, error: error);
      }
    }
    return (items: empty, next: cursor, error: null);
  }

  static Future<_HongguoSearchPage> _searchPage(
    String query, int page, _HongguoSearchPage? previous, http.Client transport, Stopwatch watch,
  ) async {
    final seen = previous?.seen ?? const <String>{};
    final names = page == 1 ? _searchNames(transport, query) : Future.value(<Map<String, String>>[]);
    final cards = <String, Map<String, String>>{};
    void merge(Map<String, String> card) {
      final id = card['vod_id']!;
      if (!_idPattern.hasMatch(id) || card['vod_name']!.isEmpty || seen.contains(id)) return;
      final existing = cards.putIfAbsent(id, () => card);
      for (final field in const ['vod_pic', 'vod_content', 'vod_remarks', 'type_id']) {
        if (existing[field]!.isEmpty) existing[field] = card[field]!;
      }
    }
    void mergeSummaries(Iterable<hongguo.SeriesSummary> rows) {
      for (final series in rows) {
        merge(_searchCard(series.id, series.title, series.coverUrl,
          series.description, series.episodeCount, series.category));
      }
    }

    _HongguoCursor? drama = previous == null ? _firstHongguoCursor : previous.drama;
    _HongguoCursor? combined = previous == null ? _firstHongguoCursor : previous.combined;
    Object? nativeFailure;
    hongguo.OpenhongguoClient? client;
    try {
      final sdk = await _sdk(_openClient(), 5, 'client');
      client = sdk;
      final results = await Future.wait([
        _searchBatch(sdk, query, '剧集', drama, seen, watch),
        _searchBatch(sdk, query, '综合', combined, seen, watch),
      ]);
      for (final result in results) { mergeSummaries(result.items); }
      drama = results[0].next;
      combined = results[1].next;
      nativeFailure = results[0].error ?? results[1].error;
    } catch (error) { nativeFailure = error; }
    for (final row in await names) { merge(row); }
    if (cards.isEmpty && nativeFailure != null && (page == 1 || drama != null || combined != null)) {
      throw FormatException(nativeFailure is _PreparationFailure
        ? nativeFailure.message : '红果搜索暂不可用，请重试');
    }
    final sdk = client;
    String? relatedWarning;
    if(page==1&&sdk!=null){
      final remaining=const Duration(seconds:9)-watch.elapsed;
      final related=await HongguoSearchRelated.complete(query:query,rows:cards.values.toList(),
        album:relatedSeasons,names:(word)=>_searchNames(transport,word),
        budget:remaining>const Duration(seconds:4)?const Duration(seconds:4):remaining);
      for(final row in related.cards){merge(row);}
      if(related.incomplete)relatedWarning='部分系列季数暂未补齐，可重试搜索';
    }
    final budget = const Duration(seconds: 10) - watch.elapsed;
    final missing = cards.keys.where((id) => cards[id]!['vod_pic']!.isEmpty).take(50).toList();
    if (sdk != null && budget > const Duration(milliseconds: 300)) {
      await Future.wait([
        for (var start = 0; start < missing.length; start += 10)
          () async {
            try {
              final details = await sdk.getSeriesBatch(missing.skip(start).take(10).toList()).timeout(budget);
              for (final detail in details) {
                final series = detail.series;
                if (series != null && cards.containsKey(series.id)) {
                  merge(_searchCard(series.id, cards[series.id]!['vod_name']!, series.coverUrl,
                    series.description, series.episodeCount, series.category));
                }
              }
            } catch (_) { /* Keep the searchable rows if covers are temporarily unavailable. */ }
          }(),
      ]);
      final remaining = const Duration(seconds: 11) - watch.elapsed;
      if (remaining > const Duration(milliseconds: 300)) {
        await Future.wait([
          for (final id in missing.where((id) => cards[id]!['vod_pic']!.isEmpty).take(6))
            () async {
              try {
                final series = await sdk.getSeries(id).timeout(remaining);
                if (series.id == id) merge(_searchCard(series.id, cards[id]!['vod_name']!, series.coverUrl,
                  series.description, series.episodeCount, series.category));
              } catch (_) { /* A missing cover does not remove a result. */ }
            }(),
        ]);
      }
    }
    return _HongguoSearchPage(cards.values.toList(), {...seen, ...cards.keys}, drama, combined,relatedWarning);
  }

  static final _seriesCache = <String, ({DateTime expires, Future<_HongguoSeries?> data})>{};

  static Future<hongguo.Album> relatedSeasons(String id) async {
    final sdk = await _openClient().timeout(const Duration(seconds: 8));
    try {
      final seasons = await sdk.seriesSeasonList(id).timeout(const Duration(seconds: 20));
      if (seasons.length >= 2 && seasons.any((season) => season.seriesId == id)) {
        return hongguo.Album(seasons: seasons, seasonCount: seasons.length);
      }
    } catch (_) { /* The verified album lookup is independent of the row request. */ }
    return sdk.seasons(id).timeout(const Duration(seconds: 13));
  }

  static Future<_HongguoSeries?> _seriesDetails(String id) async {
    final now = DateTime.now();
    _seriesCache.removeWhere((_, value) => !value.expires.isAfter(now));
    final cached = _seriesCache[id];
    if (cached != null) return cached.data;
    if (_seriesCache.length >= 12) _seriesCache.remove(_seriesCache.keys.first);
    final request = _fetchSeriesDetails(id);
    _seriesCache[id] = (expires: now.add(const Duration(seconds: 90)), data: request);
    final result = await request;
    if ((result == null || result.episodes.isEmpty) &&
        identical(_seriesCache[id]?.data, request)) _seriesCache.remove(id);
    return result;
  }

  static Future<_HongguoSeries?> _fetchSeriesDetails(String id) async {
    hongguo.OpenhongguoClient sdk;
    try { sdk = await _openClient().timeout(const Duration(seconds: 8)); }
    catch (_) { return null; }
    hongguo.Series? series;
    final episodes = <int, hongguo.Episode>{};
    void add(Iterable<hongguo.Episode> items) {
      for (final item in items) {
        if (item.seriesId == id && item.number > 0 && item.number <= 10000 && _idPattern.hasMatch(item.id)) {
          episodes.putIfAbsent(item.number, () => item);
        }
      }
    }
    try {
      final detail = await sdk.getSeriesDetail(id).timeout(const Duration(seconds: 18));
      if (detail.series?.id == id) { series = detail.series; add(detail.episodes); }
    } catch (_) { /* The batch endpoint can still supply a missing directory. */ }
    if (episodes.isEmpty || (series?.episodeCount ?? 0) > episodes.length) {
      try {
        final details = await sdk.getSeriesBatch([id]).timeout(const Duration(seconds: 7));
        final detail = details.where((item) => item.series?.id == id).firstOrNull;
        if (detail != null) { series ??= detail.series; add(detail.episodes); }
      } catch (_) { /* Keep the episodes already returned by single-series detail. */ }
    }
    return series == null && episodes.isEmpty ? null : (series: series, episodes: episodes.values.toList());
  }

  static Future<Map<String, dynamic>?> detailCatalog(
    String id, Future<Map<String, dynamic>?> publicCatalog, {
    bool preferNativeEpisodes = false,
  }) async {
    if (!_idPattern.hasMatch(id)) return publicCatalog;
    final pending = _seriesDetails(id);
    final web = await publicCatalog;
    // Do not let a stalled secondary directory hold up a full public listing.
    // Android relies on native availability flags and must wait for that result.
    final native = !preferNativeEpisodes && completeHongguoDirectory(web, id)
        ? await pending.timeout(const Duration(milliseconds: 250), onTimeout: () => null)
        : await pending;
    if (native == null) return web;
    final rows = web?['list'] ?? web?['items'];
    final current = rows is List ? rows.whereType<Map>().where((row) => '${row['vod_id'] ?? row['id']}' == id).firstOrNull : null;
    final nativeSeries = native.series;
    if (current == null && (nativeSeries == null || nativeSeries.title.trim().isEmpty)) return web;
    final row = <String, dynamic>{if (current != null) ...Map<String, dynamic>.from(current)};
    if (nativeSeries != null) {
      final fields = _searchCard(id, nativeSeries.title, nativeSeries.coverUrl,
        nativeSeries.description, nativeSeries.episodeCount, nativeSeries.category);
      for (final entry in fields.entries) {
        if (entry.value.isNotEmpty && '${row[entry.key] ?? ''}'.trim().isEmpty) row[entry.key] = entry.value;
      }
    }
    final lanes = row['qiye_lanes'];
    if (lanes is List && lanes.length > 1 || '${row['vod_play_url'] ?? ''}'.isNotEmpty) return web;
    final lane = lanes is List ? lanes.whereType<Map>().firstOrNull : null;
    final entries = lane?['episodes'];
    final byNumber = <int, Map<String, dynamic>>{};
    final nativeNumbers = <int>{};
    final ids = <String>{};
    if (preferNativeEpisodes) {
      // Keep each native ID with its number, including explicit unavailable
      // episodes, so a webpage token cannot override that decision.
      for (final episode in native.episodes) {
        if (!nativeNumbers.add(episode.number) || !ids.add(episode.id)) continue;
        if (episode.playable) {
          byNumber[episode.number] = _nativeEpisodeEntry(id, episode);
        }
      }
    }
    if (entries is List) {
      for (final entry in entries.whereType<Map>()) {
        final token = _episodeToken(entry['token']);
        final number = token?['index'];
        final videoId = token?['videoId'];
        if (token?['seriesId'] != id || number is! int || number < 1 || videoId is! String ||
            (videoId.isEmpty ? number != 1 : !_idPattern.hasMatch(videoId))) {
          continue;
        }
        if (preferNativeEpisodes && (nativeNumbers.contains(number) || ids.contains(videoId))) continue;
        byNumber[number] = Map<String, dynamic>.from(entry);
        ids.add(videoId);
      }
    }
    if (!preferNativeEpisodes) {
      for (final episode in native.episodes) {
        if (!episode.playable || byNumber.containsKey(episode.number) || !ids.add(episode.id)) continue;
        byNumber[episode.number] = _nativeEpisodeEntry(id, episode);
      }
    }
    if (byNumber.isEmpty) {
      return preferNativeEpisodes && native.episodes.isNotEmpty
          ? {...?web, 'list': [{...row, 'qiye_lanes': []}]}
          : web;
    }
    final numbers = byNumber.keys.toList()..sort();
    final publicTotal = RegExp(r'^(?:已读取\d+/|共)?(\d+)集$').firstMatch('${row['vod_remarks'] ?? ''}')?.group(1);
    final total = math.max(nativeSeries?.episodeCount ?? 0, int.tryParse(publicTotal ?? '') ?? 0);
    row['vod_remarks'] = total > numbers.length ? '已读取${numbers.length}/$total集' : '共${numbers.length}集';
    row['qiye_lanes'] = [{'name': lane?['name'] ?? '公开网页线路', 'episodes': [for (final number in numbers) byNumber[number]!]}];
    return {...?web, 'list': [row]};
  }

  static Map<String, String> _nativeEpisodeEntry(String id, hongguo.Episode episode) => {
    'title': '第${episode.number}集',
    'token': jsonEncode({'seriesId': id, 'videoId': episode.id, 'index': episode.number, 'nativeCatalog': true}),
  };

  static Map? _episodeToken(dynamic raw) {
    if (raw is! String) return null;
    try {
      final value = jsonDecode(raw);
      return value is Map ? value : null;
    } on FormatException { return null; }
  }

  static Uri? nativePlaybackPage(String series, String token) {
    final data = _episodeToken(token);
    final videoId = data?['videoId'];
    if (data?['seriesId'] != series || videoId is! String || data?['nativeCatalog'] != true) return null;
    return danmakuUri(series, videoId);
  }

  static Uri? _mediaUri(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty)
      return null;
    return uri;
  }

  static void _check(bool Function() cancelled) {
    if (cancelled()) throw const FormatException('红果播放准备已取消');
  }

  static Future<MediaLink> prepare(
    HongguoEpisodeLink link,
    bool Function() cancelled, {
    bool directOnly = false,
    bool speculative = false,
    void Function(bool downloading)? onStage,
    void Function(int received)? onBytes,
    void Function(Map<String, Object?>)? onResolution,
  }) async {
    var resolution = <String, Object?>{};
    void report(Map<String, Object?> value) {
      resolution = value;
      if (!cancelled()) onResolution?.call(value);
    }
    final watch = Stopwatch()..start();
    try {
      try {
        return await _prepare(link, cancelled, directOnly: directOnly, speculative: speculative || directOnly, onStage: onStage, onBytes: onBytes, onResolution: report);
      } on _PreparationFailure catch (failure) {
        final expired = failure.code == 'hongguo-media-expired';
        final transient = const {'hongguo-media-http-410', 'hongguo-media-http-500',
          'hongguo-media-http-502', 'hongguo-media-http-503', 'hongguo-media-http-504'}.contains(failure.code);
        if (cancelled() || !expired && (!transient || watch.elapsed >= const Duration(seconds: 12))) rethrow;
        return await _prepare(link, cancelled, directOnly: directOnly, speculative: speculative || directOnly, onStage: onStage, onBytes: onBytes, onResolution: report);
      }
    } on _PreparationFailure catch (failure) {
      throw HongguoPlaybackFailure(link.uri, failure.code, failure.message,
          diagnostics: failure.diagnostics.isEmpty ? resolution : failure.diagnostics);
    } catch (_) {
      throw HongguoPlaybackFailure(link.uri, 'hongguo-local', '红果本机播放准备失败', diagnostics: resolution);
    }
  }

  static Future<T> _sdk<T>(Future<T> task, int seconds, String stage) async {
    try {
      return await task.timeout(Duration(seconds: seconds));
    } on hongguo.OpenhongguoException catch (error) {
      final seconds = (error.retryAfterMs / 1000).ceil();
      final reason = switch (error.code) {
        hongguo.ErrorCode.rateLimited => seconds > 0 ? '播放请求暂受限，请在 $seconds 秒后重试' : '播放请求暂受限，请稍后重试',
        hongguo.ErrorCode.transport => '请求服务失败，请重试',
        hongguo.ErrorCode.timeout => '请求超时，请稍后重试',
        hongguo.ErrorCode.deviceRejected => '匿名设备未获授权',
        hongguo.ErrorCode.anonymousLimited => seconds > 0
          ? '内置线路暂未返回视频，可在 $seconds 秒后重试或打开本集官网页'
          : '播放线路未返回视频，可在红果官网打开本集',
        hongguo.ErrorCode.signatureRejected => '播放请求签名未被接受，请同步红果源后重试',
        hongguo.ErrorCode.authenticationRequired => '播放接口拒绝访问，请使用红果官方播放器',
        hongguo.ErrorCode.drmProtected => '该集需要红果官方播放器授权',
        hongguo.ErrorCode.contentUnavailable => '该集暂未返回播放资源',
        _ => stage == 'search' ? '搜索接口返回失败' : '播放接口返回失败',
      };
      throw _PreparationFailure(
        'hongguo-$stage-${error.code.wire.toLowerCase()}',
        '红果$reason',
        diagnostics: hongguoModelDiagnostic(error.diagnostics),
      );
    } on TimeoutException {
      throw _PreparationFailure('hongguo-$stage-timeout', '红果请求超时，请重试');
    }
  }

  static Future<hongguo.PlaybackResult> _resolveModel(
    hongguo.OpenhongguoClient client, String episodeId, {
    required bool speculative, String stage = 'model',
    Map<String, dynamic> policy = const {},
    void Function(Map<String, Object?>)? onResolution,
  }) async {
    try {
      final result = await _sdk(_modelRequests.run((client, episodeId, speculative, HongguoSourcePolicy.fingerprint(policy)),
          () => client.resolvePlayback(episodeId, speculative: speculative,
            policy: policy.isEmpty ? null : policy,
            format: Platform.isAndroid ? 'compatible-video' : 'compatible-mp4')),
          speculative ? 4 : 18, stage);
      onResolution?.call(hongguoModelDiagnostic(result.resolution));
      return result;
    } on _PreparationFailure catch (failure) {
      onResolution?.call(failure.diagnostics);
      rethrow;
    }
  }

  static Future<MediaLink> _prepare(
    HongguoEpisodeLink link,
    bool Function() cancelled, {
    required bool directOnly,
    required bool speculative,
    void Function(bool downloading)? onStage,
    void Function(int received)? onBytes,
    void Function(Map<String, Object?>)? onResolution,
  }) async {
    final client = await _sdk(_openClient(), 8, 'client');
    _check(cancelled);
    final parts = link.uri.pathSegments;
    var episodeId = parts.length == 3 ? parts[2] : '';
    if (episodeId.isEmpty) {
      if (speculative) throw const _PreparationFailure('hongguo-next-needs-detail', '下一集需在前台刷新分集信息');
      final seriesId = parts[1];
      hongguo.Episode? first;
      hongguo.Episode? findFirst(Iterable<hongguo.Episode> items) => items.where((episode) =>
        episode.number == 1 && (!Platform.isAndroid ||
          episode.seriesId == seriesId && _idPattern.hasMatch(episode.id))).firstOrNull;
      if (Platform.isAndroid) {
        final cached = _seriesCache[seriesId];
        if (cached != null && cached.expires.isAfter(DateTime.now())) {
          first = findFirst((await cached.data)?.episodes ?? const []);
        } else {
          try {
            final details = await _sdk(client.getSeriesBatch([seriesId]), 6, 'episodes-batch');
            final series = details.where((detail) => detail.series?.id == seriesId).firstOrNull;
            first = findFirst(series?.episodes ?? const []);
          } on _PreparationFailure {
            // Try the independent detail endpoint for the same series.
          }
        }
      }
      _check(cancelled);
      first ??= findFirst((await _sdk(client.listEpisodes(seriesId), 14, 'episodes')).items);
      _check(cancelled);
      if (first != null) {
        link.plan?.confirmFirst(first.seriesId, first.number, first.id, first.playable);
      }
      if (Platform.isAndroid && first?.playable == false) {
        throw const _PreparationFailure('hongguo-episode-unavailable', '红果该集暂不可播放');
      }
      episodeId = first?.id ?? '';
      if (episodeId.isEmpty)
        throw const _PreparationFailure('hongguo-no-episode', '红果没有返回第 1 集');
    }
    final danmakuEpisode = danmakuUri(parts[1], episodeId);
    var result = await _resolveModel(client, episodeId, speculative: speculative, policy: link.policy, onResolution: onResolution);
    _check(cancelled);
    var playback = result.playback;
    if (playback.episodeId != episodeId) {
      throw const _PreparationFailure(
        'hongguo-episode-mismatch',
        '红果返回的分集与所选分集不一致',
      );
    }
    var streams = _usableStreams(playback);
    final needsAuxiliary = playback.streams.any(_isVvc) && streams.every(_isVvc);
    if (needsAuxiliary) {
      if (speculative) {
        throw const _PreparationFailure(
          'hongguo-codec-unsupported',
          '红果未返回适合本机预加载的视频',
        );
      }
      _check(cancelled);
      final auxiliary = await _sdk(_openAuxiliaryClient(), 8, 'aux-client');
      final alternative = await _resolveModel(auxiliary, episodeId, speculative: speculative, stage: 'aux-model', policy: link.policy, onResolution: onResolution);
      _check(cancelled);
      if (alternative.playback.episodeId != episodeId) {
        throw const _PreparationFailure('hongguo-aux-episode-mismatch', '红果备用设备返回了不同分集');
      }
      final compatible = _usableStreams(alternative.playback)
          .where((stream) => !_isVvc(stream)).toList();
      if (compatible.isEmpty) {
        throw const _PreparationFailure(
          'hongguo-codec-unsupported',
          '红果备用设备未返回本机兼容的 H.265/H.264 视频',
        );
      }
      result = alternative;
      playback = alternative.playback;
      streams = compatible;
    }
    if (playback.audioUrl.isNotEmpty) {
      throw const _PreparationFailure('hongguo-separate-audio', '红果该集需要独立音轨');
    }
    final expiresAt = playback.expiresAt > 0
      ? DateTime.fromMillisecondsSinceEpoch(playback.expiresAt * 1000) : null;
    if (expiresAt != null && !expiresAt.isAfter(DateTime.now())) {
      throw const _PreparationFailure('hongguo-media-expired', '红果播放地址已过期，请重试');
    }
    if (streams.isEmpty)
      throw const _PreparationFailure('hongguo-no-mp4', '红果没有返回本机可处理的单文件视频');
    streams.sort(_compareStreams);
    for (final stream in streams) {
      if (!playback.protected && !stream.protected) {
        return MediaLink(
          _mediaUri(stream.url)!,
          const {},
          format: stream.hls ? MediaStreamFormat.hls : MediaStreamFormat.mp4,
          danmakuEpisode: danmakuEpisode,
          expiresAt: expiresAt,
        );
      }
    }
    if (directOnly) {
      throw const _PreparationFailure('hongguo-next-needs-remux', '这集需在开始播放时准备');
    }
    final key = result.contentKey?.key;
    final singleFiles = streams.where((stream) =>
      !stream.hls && stream.encryption == 'cenc-aes-ctr').toList();
    final supported = singleFiles.where((stream) => stream.size <= _maxBytes).toList();
    final evidence = hongguoModelDiagnostic({
      ...result.resolution,
      'media': {
        'streamCount': playback.streams.length,
        'usableStreams': streams.length,
        'singleFileStreams': singleFiles.length,
        'withinSizeLimitStreams': supported.length,
        'maxBytes': _maxBytes,
        'contentKeyPresent': key != null && RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(key),
        if (result.contentKeyError != null) 'contentKeyError': result.contentKeyError!.code.wire,
      },
    });
    if (singleFiles.isEmpty) {
      throw _PreparationFailure('hongguo-media-format', '红果返回的媒体格式暂不支持本机处理', diagnostics: evidence);
    }
    if (supported.isEmpty) {
      throw _PreparationFailure('hongguo-media-size', '红果视频超过本机处理限额（96 MiB）', diagnostics: evidence);
    }
    if (key == null || !RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(key)) {
      throw _PreparationFailure(
        'hongguo-media-authorization',
        '红果未返回可用媒体授权，请使用官方支持的播放方式或稍后重试',
        diagnostics: evidence,
      );
    }
    final primary = supported.first;
    final alternative = supported
        .skip(1)
        .firstWhere(
          (stream) => _resolution(stream) < _resolution(primary),
          orElse: () => supported.skip(1).firstOrNull ?? primary,
        );
    final urls = <Uri>{
      for (final stream in [primary, alternative]) ...[
        _mediaUri(stream.url)!,
        if (_mediaUri(stream.backupUrl) case final backup?) backup,
      ],
    };
    return _prepareFiles({for (final url in urls) url:key}, danmakuEpisode,
        cancelled, onStage, onBytes);
  }

  // Only the signed standby can return this one-shot handle. Nothing from
  // the module is interpreted as a file path, command or request headers.
  // It must supply an authorized, self-contained playback result for this
  // episode. License sessions and separate tracks require the official player.
  static HongguoStandbyFile standbyFile(Uri episode, Map<String,dynamic> media,
      Uri uri, {required Future<void> Function() verify}) {
    Never refuse(String code, String message) =>
        throw HongguoPlaybackFailure(episode, code, message);
    final parts = episode.pathSegments;
    if (parts.length != 3 || episode != danmakuUri(parts[1], parts[2])) {
      refuse('standby-episode', '备用分集标识无效');
    }
    bool restricted(Map item) => const [
      'drm','drmProtected','license','licenseUrl','licenseServer','requiresLogin',
      'requiresPayment','fairplay','widevine','pssh','audioUrl','playlist','hlsKey','hls',
    ].any((field) => item[field] != null && item[field] != false && item[field] != '');
    // Some catalogs still advertise port 80. Only try their HTTPS
    // equivalent, never pass a media URL or authorization over cleartext.
    Uri secure(Uri value) => value.scheme == 'http' && !value.hasPort
        ? value.replace(scheme:'https') : value;
    final mainUrl = secure(uri);
    if (restricted(media) || const {'hls','dash'}.contains(media['format']) ||
        !_standbyMediaUri(mainUrl) ||
        media['url'] is! String || Uri.tryParse(media['url']) != uri) {
      refuse('standby-format','请在红果官网打开本集');
    }
    final credentials = media['credentials'];
    final expires = credentials is Map ? credentials['expiresMs'] : media['expiresMs'];
    bool expired() => expires is int && expires > 0 &&
        expires <= DateTime.now().millisecondsSinceEpoch + 5000;
    if (expired()) refuse('standby-expired','备用媒体已过期');

    // Use only the per-item authorization already delivered for the chosen
    // variant. Never derive one, send it to a host, or reuse it for another URL.
    String? authorization(Map item) {
      final value = item['cencKey'];
      final List<int> bytes;
      if (value is String && value.length <= 24) {
        try { bytes = base64Decode(base64.normalize(value)); }
        on FormatException { return null; }
      } else if (value is List && value.length == 16 &&
          value.every((v) => v is int && v >= 0 && v <= 255)) {
        bytes = value.cast<int>();
      } else {
        return null;
      }
      if (bytes.length != 16) return null;
      return bytes.map((v) => v.toRadixString(16).padLeft(2,'0')).join();
    }
    final primary = authorization(media);
    if (primary == null) refuse('standby-authorization','本集缺少可用的播放授权');
    final choices = <Uri,String>{mainUrl:primary};
    // Keep the usual 720p target. If it is too large, prefer a smaller
    // quality, then the smallest distinct rendition. All share one deadline.
    final variants = media['variants'];
    final sizes = <Uri,int>{mainUrl:media['quality'] is int ? media['quality'] : 0};
    if (variants is List) {
      for (final row in variants.take(24).whereType<Map>()) {
        if (restricted(row) || row['url'] is! String || row['quality'] is! int) continue;
        final raw = Uri.tryParse(row['url']);
        if (raw == null) continue;
        final candidate = secure(raw);
        if (!_standbyMediaUri(candidate) || choices.containsKey(candidate)) continue;
        final grant = authorization(row);
        if (grant == null) continue;
        choices[candidate] = grant;
        sizes[candidate] = row['quality'];
      }
    }
    final preferred = choices.keys.where((u) => sizes[u] == _preferredResolution).firstOrNull ?? mainUrl;
    final preferredHeight = sizes[preferred]!;
    final smaller = choices.keys.where((u) => u != preferred && sizes[u]! > 0 &&
        (preferredHeight <= 0 || sizes[u]! < preferredHeight)).toList()
      ..sort((a,b) => sizes[b]!.compareTo(sizes[a]!));
    final selected = <Uri,String>{preferred: choices[preferred]!};
    if (smaller.isNotEmpty) {
      selected[smaller.first] = choices[smaller.first]!;
      selected[smaller.last] = choices[smaller.last]!;
    }
    return HongguoStandbyFile(episode, (cancelled, stage, bytes) async {
      await verify();
      if (cancelled()) throw const RequestCancelled();
      if (expired()) refuse('standby-expired','备用媒体已过期');
      try {
        final link = await _prepareFiles(selected, episode, cancelled, stage, bytes, standby:true);
        try {
          await verify();
          if (cancelled()) throw const RequestCancelled();
          return link;
        } catch (_) {
          await release(link);
          rethrow;
        }
      } on _PreparationFailure catch (error) {
        throw HongguoPlaybackFailure(episode,error.code,error.message);
      }
    });
  }

  static bool _standbyMediaUri(Uri uri) {
    final host = uri.host;
    return _mediaUri(uri.toString()) != null && !uri.hasFragment &&
        host.contains('.') && !host.endsWith('.') && InternetAddress.tryParse(host) == null &&
        !const ['localhost','local','internal','invalid'].contains(host.split('.').last) &&
        !RegExp(r'\.(m3u8?|mpd)$',caseSensitive:false).hasMatch(uri.path);
  }

  // Both routes share the same native pipeline, size limits and cleanup.
  static Future<MediaLink> _prepareFiles(Map<Uri,String> files, Uri? danmakuEpisode,
      bool Function() cancelled, void Function(bool)? onStage, void Function(int)? onBytes,
      {bool standby = false}) async {
    final directory = await Directory.systemTemp.createTemp('qiye-hongguo-');
    try {
      final input = File('${directory.path}/input.mp4');
      final output = File('${directory.path}/episode.mp4');
      var failure = const _PreparationFailure(
        'hongguo-media-download',
        '红果媒体下载失败',
      );
      final downloadClock = Stopwatch()..start();
      for (final url in files.keys.take(3)) {
        _check(cancelled);
        final remaining = const Duration(seconds: 30) - downloadClock.elapsed;
        if (remaining <= Duration.zero) break;
        try {
          onStage?.call(true);
          await _download(url, input, cancelled, remaining, onBytes, standby:standby);
        } on _PreparationFailure catch (error) {
          if (standby && error.code.startsWith('hongguo-media-http-') &&
              !const {'hongguo-media-http-500','hongguo-media-http-502',
                'hongguo-media-http-503','hongguo-media-http-504'}.contains(error.code)) rethrow;
          failure = error;
          continue;
        } on IOException {
          failure = const _PreparationFailure(
            'hongguo-media-download',
            '红果媒体下载失败',
          );
          continue;
        } on TimeoutException {
          failure = const _PreparationFailure(
            'hongguo-media-timeout',
            '红果媒体下载超时',
          );
          continue;
        }
        _check(cancelled);
        try {
          onStage?.call(false);
          await _remux(input, output, files[url]!);
        } on _PreparationFailure catch (error) {
          failure = error;
          if (await output.exists()) await output.delete();
          continue;
        }
        _check(cancelled);
        await input.delete();
        return MediaLink(output.uri, const {}, format: MediaStreamFormat.mp4, danmakuEpisode: danmakuEpisode);
      }
      throw failure;
    } catch (_) {
      await _remove(directory);
      rethrow;
    }
  }

  static Future<void> _download(
    Uri uri,
    File file,
    bool Function() cancelled,
    Duration remaining,
    void Function(int received)? onBytes, {
    bool standby = false,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    const attemptLimit = Duration(seconds: 24);
    final timer = Timer(
      remaining < attemptLimit ? remaining : attemptLimit,
      () => client.close(force: true),
    );
    try {
      var target = uri;
      late HttpClientResponse response;
      for (var redirects = 0; ; redirects++) {
        _check(cancelled);
        final request = await client.getUrl(target);
        if (standby) request.headers.set(HttpHeaders.refererHeader, 'https://novel.snssdk.com/');
        request.followRedirects = false;
        response = await request.close();
        if (![301, 302, 303, 307, 308].contains(response.statusCode)) break;
        final location = response.headers.value(HttpHeaders.locationHeader);
        final next = location == null
            ? null
            : _mediaUri(target.resolve(location).toString());
        if (redirects >= 2 || next == null || standby && !_standbyMediaUri(next)) {
          throw const _PreparationFailure(
            'hongguo-media-redirect',
            '红果媒体跳转不可用',
          );
        }
        await response.drain<void>();
        target = next;
      }
      if (response.statusCode != 200) {
        throw _PreparationFailure(
          'hongguo-media-http-${response.statusCode}',
          '红果媒体服务器返回 HTTP ${response.statusCode}',
        );
      }
      if (response.contentLength > _maxBytes) {
        throw const _PreparationFailure('hongguo-media-size', '红果视频超过本机处理限额');
      }
      var count = 0;
      final output = file.openWrite();
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 9),
        )) {
          _check(cancelled);
          count += chunk.length;
          if (count > _maxBytes)
            throw const _PreparationFailure(
              'hongguo-media-size',
              '红果视频超过本机处理限额',
            );
          output.add(chunk);
          onBytes?.call(chunk.length);
        }
      } finally {
        await output.close();
      }
      if (count == 0 ||
          response.contentLength >= 0 && count != response.contentLength) {
        throw const _PreparationFailure(
          'hongguo-media-incomplete',
          '红果媒体响应不完整',
        );
      }
    } finally {
      timer.cancel();
      client.close(force: true);
    }
  }

  static Future<void> _remux(File input, File output, String key) async {
    final done = Completer<FFmpegSession>();
    final session = await FFmpegKit.executeWithArgumentsAsync(
      [
        '-hide_banner',
        '-loglevel',
        'error',
        '-nostdin',
        '-xerror',
        '-decryption_key',
        key,
        '-f',
        'mov',
        '-i',
        input.path,
        '-map',
        '0:v:0',
        '-map',
        '0:a:0?',
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        '-f',
        'mp4',
        output.path,
      ],
      (finished) {
        if (!done.isCompleted) done.complete(finished);
      },
    );
    try {
      final finished = await done.future.timeout(const Duration(seconds: 18));
      if (!ReturnCode.isSuccess(await finished.getReturnCode()) ||
          !await output.exists() ||
          await output.length() == 0) {
        throw const _PreparationFailure('hongguo-remux', '红果视频无法转成系统可播放的格式');
      }
    } on TimeoutException {
      await FFmpegKit.cancel(session.getSessionId());
      throw const _PreparationFailure('hongguo-remux-timeout', '红果本机视频处理超时');
    }
  }

  static Future<void> release(MediaLink link) async {
    if (link.uri.scheme == 'file') await _remove(File.fromUri(link.uri).parent);
  }

  static Future<void> _remove(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      /* Already removed. */
    }
  }
}

