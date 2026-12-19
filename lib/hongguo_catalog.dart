import 'dart:convert';
import 'package:openhongguo/openhongguo.dart' as hg;
import 'hongguo_playback.dart';

/// The source supplies labels and IDs. No fixed category count or title-based
/// season inference is required in the application.
class HongguoCatalog {
  static const _recommendationGenres = {
    'hg-feed': 'short_play',
    'hg-feed.comic_series': 'comic_series',
    'hg-feed.ai_series': 'ai_series',
  };
  static const _genres = ['short_play', 'comic_series', 'ai_series'];
  static Future<Map<String, String>>? _categories;
  static DateTime _expires = DateTime(2000);
  static String filterId(Map<String, List<String>> values) =>
      'hg-filter.${base64Url.encode(utf8.encode(jsonEncode(values))).replaceAll('=', '')}';
  static Map<String, List<String>> filter(String id) {
    final raw = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(id.substring('hg-filter.'.length)))));
    if (raw is! Map || raw.length > 8) throw const FormatException('红果分类无效');
    const keys = {'genre','category_dim_theme','category_dim_role','category_dim_epoch','sort','gender','online_time','creation_status'};
    return {for (final e in raw.entries)
      if (keys.contains(e.key) && e.value is List && (e.value as List).length <= 4)
        '${e.key}': (e.value as List).whereType<String>().toList()};
  }
  static Future<Map<String, String>> categories({bool refresh = false}) async {
    if (!refresh && _categories != null && DateTime.now().isBefore(_expires)) return _categories!;
    final pending = _readCategories();
    _categories = pending;
    _expires = DateTime.now().add(const Duration(minutes: 20));
    try { return await pending; }
    catch (_) { if (identical(_categories, pending)) _categories = null; rethrow; }
  }
  static Future<Map<String, String>> _readCategories() async {
    final client = await HongguoPlayback.catalogClient();
    final out = <String, String>{
      'hg-feed': '推荐',
      'hg-feed.comic_series': '漫剧推荐',
      'hg-feed.ai_series': 'AI剧推荐',
      filterId({}): '全部',
      'hg-rank.all': '总热播榜', 'hg-rank.human': '真人剧榜',
      'hg-rank.comic': '漫剧榜', 'hg-rank.ai': 'AI剧榜',
      filterId({'genre':['short_play']}): '真人剧',
      filterId({'genre':['comic_series']}): '漫剧',
      filterId({'genre':['ai_series']}): 'AI剧',
    };
    final names = <String>{...out.values};
    // The all-genre panel is authoritative. Genre panels add options which
    // only exist for that content type; keep their exact query dimension.
    for (final genre in ['', 'short_play', 'comic_series', 'ai_series']) {
      try {
        final panel = await client.shortFilterPanel(genre).timeout(const Duration(seconds: 8));
        for (final row in panel.where((r) => r.key.startsWith('category_dim_'))) {
          for (final option in row.options) {
            final name = option.name.trim(), value = option.value.trim();
            if (name.isEmpty || value.isEmpty || name == '全部' || !names.add(name)) continue;
            out[filterId({if (genre.isNotEmpty) 'genre':[genre],row.key:[value]})] = name;
          }
        }
      } catch (_) { if (genre.isEmpty) rethrow; }
    }
    return out;
  }
  static Future<List<String>> suggestions(String query) async {
    final word = query.trim();
    if (word.isEmpty || word.length > 100) return [];
    final client = await HongguoPlayback.catalogClient();
    final values = await client.suggest(word).timeout(const Duration(seconds: 5));
    return values.map((v) => v.text.trim().isNotEmpty ? v.text.trim() : v.keyword.trim())
        .where((s) => s.isNotEmpty).toSet().take(12).toList();
  }
  static final _sessions = <(String, String), _CatalogSession>{};

  static List<Map<String, List<String>>> _feeds(String id) {
    if (_recommendationGenres[id] case final genre?) {
      return [{'genre': [genre]}];
    }
    if (id.startsWith('hg-rank.')) return [const {}];
    final selections = filter(id);
    if (selections.isEmpty) {
      return [
        for (final genre in _genres) {'genre': [genre], 'sort': ['online_time']},
      ];
    }
    // The named genres are the latest catalog. Other filters retain the
    // dimensions and sort the user chose.
    if (selections.length == 1 && selections['genre']?.length == 1) {
      selections['sort'] = ['online_time'];
    }
    return [selections];
  }

  static Future<Map<String, dynamic>> browse(String id, int page, {String scope = ''}) async {
    if (page < 1 || page > 1000 || !recognizes(id)) {
      throw const FormatException('红果目录无效');
    }
    final key = (scope, id);
    var session = _sessions.remove(key);
    if (session == null || (page == 1 && session.firstPageDelivered)) {
      session = _CatalogSession(id, _feeds(id));
    }
    _sessions[key] = session;
    if (_sessions.length > 16) _sessions.remove(_sessions.keys.first);
    final result = await session.read(page);
    if (page == 1) session.firstPageDelivered = true;
    return {'list': result.cards, 'pagecount': result.cursors.any((cursor) => cursor != null) ? page + 1 : page};
  }

  static bool recognizes(String id) => _recommendationGenres.containsKey(id) || id.startsWith('hg-filter.') ||
      const {'hg-rank.all','hg-rank.human','hg-rank.comic','hg-rank.ai'}.contains(id);
}

class _CatalogSession {
  _CatalogSession(this.id, this.feeds);

  final String id;
  final List<Map<String, List<String>>> feeds;
  final _pages = <int, Future<_Page>>{};
  final _batches = <(int, int), Future<_Batch>>{};
  final _seen = <String>{};
  bool firstPageDelivered = false;

  Future<_Page> read(int page) async {
    if (_pages[page] case final cached?) return cached;
    final pending = _read(page);
    _pages[page] = pending;
    try {
      final value = await pending;
      for (var feed = 0; feed < feeds.length; feed++) {
        _batches.remove((page, feed));
      }
      return value;
    } catch (_) {
      if (identical(_pages[page], pending)) _pages.remove(page);
      rethrow;
    }
  }

  Future<_Page> _read(int page) async {
    final previous = page == 1 ? null : await read(page - 1);
    final batches = await Future.wait<_Batch>([
      for (var feed = 0; feed < feeds.length; feed++)
        if (previous == null || previous.cursors[feed] != null)
          _readFeed(page, feed, previous?.cursors[feed])
        else
          Future<_Batch>.value((items: const <hg.SeriesSummary>[], cursor: null)),
    ]);
    final cards = <Map<String, dynamic>>[];
    // Interleave the three catalogs so each genre is visible from the first
    // screen. Keep a shared ID set without mixing their continuation tokens.
    final count = batches.fold(0, (count, batch) =>
        batch.items.length > count ? batch.items.length : count);
    for (var index = 0; index < count; index++) {
      for (final batch in batches) {
        if (index >= batch.items.length) continue;
        final item = batch.items[index];
        if (item.id.isEmpty || item.title.trim().isEmpty || !_seen.add(item.id)) continue;
        cards.add({
          'vod_id': item.id, 'vod_name': item.title, 'vod_pic': item.coverUrl,
          'vod_content': item.description, 'vod_remarks': item.episodeCount > 0 ? '共${item.episodeCount}集' : '',
          'type_id': id,
        });
      }
    }
    return (cards: cards, cursors: batches.map((batch) => batch.cursor).toList());
  }

  Future<_Batch> _readFeed(int page, int feed, String? cursor) async {
    final key = (page, feed);
    if (_batches[key] case final cached?) return cached;
    final pending = _request(feeds[feed], cursor);
    _batches[key] = pending;
    try {
      return await pending;
    } catch (_) {
      if (identical(_batches[key], pending)) _batches.remove(key);
      rethrow;
    }
  }

  Future<_Batch> _request(Map<String, List<String>> selections, String? cursor) async {
    final client = await HongguoPlayback.catalogClient().timeout(const Duration(seconds: 5));
    if (id.startsWith('hg-rank.')) {
      final data = await client.shortRank(hg.ShortRankQuery(content: id.substring(8), cursor: cursor))
          .timeout(const Duration(seconds: 10));
      return (items: [
        for (final item in data.items)
          hg.SeriesSummary(id: item.seriesId, title: item.title, coverUrl: item.coverUrl,
              description: item.intro, episodeCount: item.episodeCount),
      ], cursor: data.hasMore && data.cursor.isNotEmpty && data.cursor != cursor ? data.cursor : null);
    }
    final data = await client.shortFilter(hg.ShortFilterQuery(
      selections: cursor == null ? selections : null, cursor: cursor,
    )).timeout(const Duration(seconds: 10));
    if (data.hasMore && (data.cursor.isEmpty || data.cursor == cursor)) {
      throw const FormatException('红果分页没有前进，请重试当前页');
    }
    return (items: data.items, cursor: data.hasMore ? data.cursor : null);
  }
}

typedef _Page = ({
  List<Map<String, dynamic>> cards,
  List<String?> cursors,
});
typedef _Batch = ({List<hg.SeriesSummary> items, String? cursor});
