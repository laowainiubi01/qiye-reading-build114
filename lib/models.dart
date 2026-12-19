import 'dart:convert';
import 'package:html/parser.dart' as html;

enum MediaKind { novel, drama, audio, comic }

String? portableVideoModuleId(Object? script) {
  if (script is! Map || script['bundle'] is! String) return null;
  final config = script['ext'];
  if (config is Map && config['moduleId'] is String) return config['moduleId'] as String;
  final path = Uri.tryParse('${script['api'] ?? ''}')?.pathSegments.lastOrNull;
  return switch (path) {
    'diguo.js' => 'dsd',
    final String file when file.endsWith('.js') => file.substring(0, file.length - 3),
    _ => null,
  };
}

String sourceNameWithNetworkHint(String name, String? moduleId) =>
    const {'dsd', 'yeguo', 'missav'}.contains(moduleId) && !name.contains('需翻墙')
        ? '$name（需翻墙）' : name;

extension KindDisplay on MediaKind {
  String get label => switch (this) {
    MediaKind.novel => '小说', MediaKind.drama => '短剧',
    MediaKind.audio => '听书', MediaKind.comic => '漫画',
  };
}

class SourceRule {
  final String name, url, group;
  final int type;
  final bool enabled;
  final bool enabledExplore;
  final List<ExploreCategory> categories;
  final Map<String, dynamic> raw;
  const SourceRule(this.name, this.url, this.group, this.type, this.raw,
      {this.enabled = true, this.enabledExplore = true, this.categories = const []});
  String? get videoModuleId {
    final video = raw['videoSource'];
    return video is Map ? portableVideoModuleId(video['script']) : null;
  }
  String get displayName => sourceNameWithNetworkHint(name, videoModuleId ??
      (raw['channelScope'] == 'drama' ? switch (name.trim().toLowerCase()) {
        '帝果' => 'dsd', '野果' => 'yeguo', 'missav' => 'missav', _ => null,
      } : null));
  factory SourceRule.fromJson(Map<String, dynamic> j) => SourceRule(
    '${j['bookSourceName'] ?? j['sourceName'] ?? '未命名书源'}',
    '${j['bookSourceUrl'] ?? j['sourceUrl'] ?? ''}',
    '${j['bookSourceGroup'] ?? j['group'] ?? ''}',
    int.tryParse('${j['bookSourceType'] ?? j['sourceType'] ?? 0}') ?? 0,
    j, enabled: sourceFlag(j['enabled']), enabledExplore: sourceFlag(j['enabledExplore']),
    categories: parseExploreCategories(j['categories'] ?? j['found'] ?? j['exploreUrl']),
  );
  SourceRule withCategories(List<ExploreCategory> rows, {MediaKind? nativeKind, List<String>? nativeKinds}) {
    final kinds = <String>{
      ...?nativeKinds,
      if (nativeKinds == null && raw['qiyeNativeKinds'] is List)
        ...(raw['qiyeNativeKinds'] as List).whereType<String>(),
      if (nativeKind != null) nativeKind.name,
    };
    return SourceRule(name, url, group, type, {...raw, 'categoriesLoaded': true,
      'qiyeNativeKinds': kinds.toList()}, enabled: enabled,
      enabledExplore: enabledExplore, categories: rows);
  }
  bool nativeCategoryLoaded(MediaKind kind) => !isQiyeAggregate ||
    (raw['qiyeNativeKinds'] is List && (raw['qiyeNativeKinds'] as List).contains(kind.name));
  Set<MediaKind>? get serverCategories {
    final values = raw['bookSourceCategories'];
    return values is List ? values.whereType<String>().map(parseKind).whereType<MediaKind>().toSet() : null;
  }
  bool get isComposite => RegExp(r'综合|融合|聚合|全能|多合一|all.?in.?one', caseSensitive: false)
    .hasMatch('$name $group');
  bool get isQiyeAggregate => RegExp(r'光遇.*聚合|晴天.*(?:融合|聚合)|(?:v[1-7]|api|apicdn|cdn)\.(?:qingtian618\.(?:com|cn)|gyks\.cf)', caseSensitive: false)
    .hasMatch('$name $url');
  Map<String, dynamic> toSummaryJson() => {'bookSourceName': name, 'bookSourceUrl': url,
    'bookSourceGroup': group, 'enabled': enabled, 'enabledExplore': enabledExplore,
    if(raw['executionMode'] != null) 'executionMode': raw['executionMode'],
    if(raw['localOnly'] == true) 'localOnly': true,
    if(raw['accountSource'] == true) 'accountSource': true,
    if(raw['qiyeSourceRank'] is Map) 'qiyeSourceRank':raw['qiyeSourceRank'],
    if(serverCategories != null) 'bookSourceCategories': serverCategories!.map((kind) => kind.name).toList(),
    if(raw['channelScope'] != null) 'channelScope': raw['channelScope'],
    if(raw['videoSource'] is Map) 'videoSource': raw['videoSource'],
    if (raw.containsKey('bookSourceType') || raw.containsKey('sourceType')) 'bookSourceType': type};
}

bool sourceFlag(dynamic value) => value != false && value != 0 &&
  '${value ?? ''}'.toLowerCase() != 'false' && '$value' != '0';

MediaKind? kindHint(String value) {
  final text = value.toLowerCase();
  if (RegExp(r'短剧|影视|看剧|电影|电视剧|动画|video|drama|m3u8').hasMatch(text)) return MediaKind.drama;
  if (RegExp(r'听书|有声|声书|广播剧|音频|audio|\bfm\b').hasMatch(text)) return MediaKind.audio;
  if (RegExp(r'漫画|漫源|comic|manga').hasMatch(text)) return MediaKind.comic;
  if (RegExp(r'小说|文字|文学|novel|ebook').hasMatch(text)) return MediaKind.novel;
  return null;
}

class ExploreCategory {
  final String title, url;
  final MediaKind? kind;
  final String? webEntryId;
  const ExploreCategory(this.title, this.url, [this.kind, this.webEntryId]);
  bool get isHeader => url.isEmpty && webEntryId == null;
  Map<String, dynamic> toJson() => {'title': title, 'url': url,
    if (kind != null) 'kind': kind!.name, if (webEntryId != null) 'webEntryId': webEntryId};
}

List<ExploreCategory> parseExploreCategories(dynamic input) {
  var value = input;
  for (var depth = 0; depth < 6; depth++) {
    if (value is Map) {
      value = value['found'] ?? value['categories'] ?? value['exploreUrl'] ?? value['data'];
      continue;
    }
    if (value is! String) break;
    final text = value.trim();
    if (text.isEmpty || text.startsWith('@js:') || text.startsWith('<js>')) return [];
    try { value = jsonDecode(text); continue; }
    catch (_) {
      value = text.split(RegExp(r'&&|\r?\n')).where((line) => line.trim().isNotEmpty).map((line) {
        final split = line.indexOf('::');
        return {'title': split < 0 ? line.trim() : line.substring(0, split).trim(),
          'url': split < 0 ? '' : line.substring(split + 2).trim()};
      }).toList();
    }
    break;
  }
  if (value is! List) return [];
  final rows = <ExploreCategory>[];
  MediaKind? section;
  void add(dynamic item, [MediaKind? parent]) {
    if (item is! Map) return;
    final title = '${item['title'] ?? item['name'] ?? ''}'.trim();
    final url = '${item['url'] ?? item['ruleFindUrl'] ?? ''}'.trim();
    final explicit = parseKind(item['kind']?.toString()) ?? kindHint(title);
    final selected = explicit ?? parent ?? section;
    final webEntryId = item['webEntryId']?.toString();
    final entry = ExploreCategory(title, url, selected, webEntryId);
    if (title.isNotEmpty) rows.add(entry);
    final children = item['children'] ?? item['categories'];
    if (children is List) {
      for (final child in children) { add(child, selected); }
    } else if (entry.isHeader && explicit != null) {
      section = explicit;
    }
  }
  for (final item in value) { add(item); }
  return rows;
}

Set<MediaKind> sourceKinds(SourceRule source, [MediaKind? extra]) {
  final managed = source.serverCategories;
  if (managed != null) return managed;
  final scoped = parseKind(source.raw['channelScope']?.toString());
  if (scoped != null) return {scoped};
  final result = <MediaKind>{};
  if (source.isQiyeAggregate) result.addAll(MediaKind.values);
  if (source.categories.isEmpty || source.categories.any((c) => !c.isHeader && c.kind == null) ||
      source.raw.containsKey('bookSourceType') || source.raw.containsKey('sourceType') ||
      kindHint('${source.name} ${source.group}') != null) {
    result.add(classifySource(source));
  }
  final text = '${source.name} ${source.group}'.toLowerCase();
  if (RegExp(r'听书|有声|声书|音频|audio').hasMatch(text)) result.add(MediaKind.audio);
  if (RegExp(r'短剧|影视|电影|电视剧|video|drama').hasMatch(text)) result.add(MediaKind.drama);
  if (RegExp(r'漫画|comic|manga').hasMatch(text)) result.add(MediaKind.comic);
  if (RegExp(r'小说|novel').hasMatch(text) && !text.contains('有声小说')) result.add(MediaKind.novel);
  for (final category in source.categories) {
    if (category.kind != null) result.add(category.kind!);
  }
  if (extra != null) result.add(extra);
  if (result.isEmpty) result.add(classifySource(source));
  return result;
}

List<ExploreCategory> categoriesFor(SourceRule source, MediaKind kind) => source.categories
  .where((category) => (category.kind ?? classifySource(source)) == kind).toList();

MediaKind classifySource(SourceRule s, [MediaKind? override]) {
  final managed = s.serverCategories;
  if (managed != null && managed.isNotEmpty) return managed.first;
  if (override != null) return override;
  final scoped = parseKind(s.raw['channelScope']?.toString());
  if (scoped != null) return scoped;
  // 视频源常保留小说/音频 type，显式频道标签优先于基础类型。
  final name = '${s.name} ${s.group}'.toLowerCase();
  if (RegExp(r'短剧|短视频|影视|电影|电视剧|video|drama|m3u8').hasMatch(name)) {
    return MediaKind.drama;
  }
  if (s.type == 2 || RegExp(r'漫画|漫源|comic|manga').hasMatch(name)) {
    return MediaKind.comic;
  }
  if (s.type == 1 || RegExp(r'听书|有声|音频|audio|\bfm\b').hasMatch(name)) {
    return MediaKind.audio;
  }
  return MediaKind.novel;
}

MediaKind? parseKind(String? name) {
  for (final value in MediaKind.values) {
    if (value.name == name) return value;
  }
  return null;
}

class Work {
  final String name, author, cover, url, intro;
  String sourceUrl;
  final int type;
  final Map<String, dynamic> raw;
  Work.fromJson(Map<String, dynamic> json)
    : raw = Map.of(json),
      name = '${json['name'] ?? json['bookName'] ?? json['title'] ?? '未命名'}',
      author = '${json['author'] ?? ''}',
      cover = [json['coverUrl'], json['cover'], json['pic'], json['poster']]
          .whereType<String>().where((value) => value.trim().isNotEmpty).firstOrNull ?? '',
      url = '${json['bookUrl'] ?? json['url'] ?? ''}',
      sourceUrl = '${json['origin'] ?? json['sourceUrl'] ?? ''}',
      intro = '${json['intro'] ?? ''}',
      type = int.tryParse('${json['type'] ?? 0}') ?? 0;
}

/// Resolve a relative cover against its work or source before using the reader base.
Uri? workPosterUri(Work work, {Uri? fallback}) {
  final raw = Uri.tryParse(work.cover.trim());
  if (raw == null || raw.toString().isEmpty || work.cover.startsWith('baseurl/')) return fallback;
  bool isWeb(Uri uri) =>
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty && uri.userInfo.isEmpty;
  if (raw.hasScheme) {
    if (isWeb(raw) && fallback != null && isWeb(fallback) &&
        fallback.origin == raw.origin && fallback.path == raw.path) return fallback;
    return isWeb(raw) ? raw : fallback;
  }
  for (final address in [work.url, work.raw['filmSourceUrl'], work.sourceUrl]) {
    final base = Uri.tryParse(address?.toString() ?? '');
    if (base == null || !isWeb(base)) continue;
    final resolved = base.resolveUri(raw);
    if (isWeb(resolved)) return resolved;
  }
  return fallback;
}

class Chapter {
  final String title, url, resourceUrl;
  final Map<String, dynamic> raw;
  final int index;
  final bool isVolume;
  Chapter.fromJson(Map<String, dynamic> j, int fallback)
      : raw = Map.of(j),
        index = int.tryParse('${j['index'] ?? fallback}') ?? fallback,
        title = '${j['title'] ?? j['chapterName'] ?? j['name'] ?? '第${fallback + 1}章'}',
        url = '${j['url'] ?? j['chapterUrl'] ?? j['chapterId'] ?? ''}',
        resourceUrl = '${j['resourceUrl'] ?? ''}',
        isVolume = j['isVolume'] == true;
}

dynamic unwrap(dynamic input) {
  var x = input;
  if (x is String) {
    try { x = jsonDecode(x); } catch (_) { return x; }
  }
  if (x is Map) {
    if (x['isSuccess'] == false || x['success'] == false ||
        (x['code'] is num && x['code'] != 0 && x['code'] != 200)) {
      throw FormatException('${x['errorMsg'] ?? x['msg'] ?? x['message'] ?? '服务器请求失败'}');
    }
    if (x.containsKey('data')) return x['data'];
    if (x.containsKey('result')) return x['result'];
  }
  return x;
}

List<Map<String, dynamic>> unpackList(dynamic input) {
  dynamic x = input;
  for (var depth = 0; depth < 8; depth++) {
    x = unwrap(x);
    if (x == null) return [];
    if (x is List) return x.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    if (x is String) {
      try { x = jsonDecode(x); continue; } catch (_) { break; }
    }
    if (x is Map) {
      const keys = ['list', 'books', 'bookSources', 'records', 'items', 'searchResults', 'data', 'result'];
      final key = keys.where(x.containsKey).firstOrNull;
      if (key != null) { x = x[key]; continue; }
    }
    break;
  }
  throw const FormatException('列表响应格式不兼容，未把未知数据当作空结果');
}

enum MediaStreamFormat { hls, mp4, dash, unknown }

class MediaLink {
  final Uri uri;
  final Map<String, String> headers;
  final MediaStreamFormat format;
  final DateTime? expiresAt;
  final bool primeNativeFirstFrame;
  final Uri? danmakuEpisode;
  final double? portraitContentRatio;
  const MediaLink(this.uri, this.headers, {
    this.format = MediaStreamFormat.unknown,
    this.expiresAt,
    this.primeNativeFirstFrame = false,
    this.danmakuEpisode,
    this.portraitContentRatio,
  });
}

/// 阅读规则支持 url,{"headers":{...}}，也可返回 HTML 媒体标签或 JSON。
MediaLink parseMediaLink(String input, {required Uri base}) {
  var text = input.trim();
  final headers = <String, String>{};
  final optionsAt = text.indexOf(',{');
  if (optionsAt > 0 && !text.startsWith('{') && !text.startsWith('[')) {
    final options = jsonDecode(text.substring(optionsAt + 1));
    if (options is Map) {
      final map = options['headers'] ?? options['header'];
      if (map is Map) map.forEach((k, v) => headers['$k'] = '$v');
    }
    text = text.substring(0, optionsAt);
  } else if (text.startsWith('{')) {
    final object = jsonDecode(text);
    if (object is! Map) throw const FormatException('媒体数据格式不正确');
    final map = object['headers'] ?? object['header'];
    if (map is Map) map.forEach((k, v) => headers['$k'] = '$v');
    String findUrl(dynamic node, [int depth = 0]) {
      if (depth > 6) return '';
      if (node is String) return node.trim();
      if (node is List) {
        for (final value in node) { final found = findUrl(value, depth + 1); if (found.isNotEmpty) return found; }
      }
      if (node is Map) {
        for (final key in ['url', 'src', 'resourceUrl', 'playUrl', 'play_url', 'videoUrl', 'video_url', 'audioUrl', 'link', 'file', 'media', 'audio', 'video', 'play', 'text', 'content', 'data', 'result']) {
          if (!node.containsKey(key)) continue;
          final found = findUrl(node[key], depth + 1);
          if (found.isNotEmpty) {
            final sourceHeaders = node['headers'] ?? node['header'];
            if (sourceHeaders is Map) sourceHeaders.forEach((k, v) => headers['$k'] = '$v');
            return found;
          }
        }
      }
      return '';
    }
    text = findUrl(object);
  } else if (text.contains('<')) {
    final doc = html.parse(text);
    text = doc.querySelector('video, audio, source')?.attributes['src'] ?? '';
    if (text.isEmpty) text = _embeddedMediaUrl(input);
    if (text.isEmpty) throw const FormatException('书源返回网页，未提供可播放媒体地址');
  }
  if (RegExp(r'\s').hasMatch(text)) text = _embeddedMediaUrl(text);
  if (text.startsWith('baseurl/')) text = text.substring('baseurl/'.length);
  if (text.isEmpty || RegExp(r'\s').hasMatch(text)) {
    throw const FormatException('书源未返回有效媒体链接');
  }
  final uri = base.resolve(text);
  if (!['http', 'https'].contains(uri.scheme)) {
    throw const FormatException('媒体地址必须使用 HTTP 或 HTTPS');
  }
  return MediaLink(uri, headers);
}

String _embeddedMediaUrl(String value) {
  final decoded = value.replaceAll(r'\/', '/').replaceAll(r'\u0026', '&').replaceAll('&amp;', '&');
  final matches = RegExp(r'''https?://[^\s"'<>]+''', caseSensitive: false).allMatches(decoded);
  for (final match in matches) {
    final url = match.group(0)!.replaceFirst(RegExp(r'[),;]+$'), '');
    if (RegExp(r'\.(?:m3u8|mp4|m4v|mov|webm|ts|mp3|m4a|aac|flac|ogg|wav|opus)(?:[?#]|$)|/(?:video|audio|media)/(?:cached|cache|proxy|stream)/|[?&](?:type|format|mime)=[^&]*(?:m3u8|mp4|mpegurl|audio|video)',
        caseSensitive: false).hasMatch(url)) return url;
  }
  return '';
}

List<MediaLink> parseImages(String input, {required Uri base}) {
  final links = <MediaLink>[];
  final seen = <String>{};
  var imageBase = base;

  Map<String, String> imageHeaders(dynamic raw) {
    if (raw is! Map) return {};
    final result = <String, String>{};
    raw.forEach((key, value) {
      if (value == null || RegExp(r'[\r\n\x00]').hasMatch('$value')) return;
      final name = '$key'.trim();
      if (name.isNotEmpty) result[name] = '$value';
    });
    return result;
  }

  void add(String value, {Map<String, String> headers = const {}}) {
    var candidate = value.trim()
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&')
        .replaceAll('&#38;', '&');
    if (candidate.isEmpty || candidate.startsWith('data:') ||
        candidate.startsWith('javascript:')) return;
    try {
      if (RegExp(r'^https?%3a', caseSensitive: false).hasMatch(candidate)) {
        candidate = Uri.decodeComponent(candidate);
      }
      final link = parseMediaLink(candidate, base: imageBase);
      if (seen.add(link.uri.toString())) {
        links.add(MediaLink(link.uri, {...link.headers, ...headers}));
      }
    } catch (_) {}
  }

  void addSrcSet(String value, {Map<String, String> headers = const {}}) {
    for (final part in value.split(',')) {
      final candidate = part.trim().split(RegExp(r'\s+')).first;
      if (candidate.isNotEmpty) add(candidate, headers: headers);
    }
  }

  final doc = html.parse(input);
  final baseHref = doc.querySelector('base[href]')?.attributes['href'];
  if (baseHref != null) {
    final resolved = base.resolve(baseHref);
    if (['http', 'https'].contains(resolved.scheme) && resolved.host.isNotEmpty) imageBase = resolved;
  }
  for (final element in doc.querySelectorAll('img, image, source, [style]')) {
    final isSource = element.localName == 'source';
    final sourceType = (element.attributes['type'] ?? '').toLowerCase();
    if (!isSource || sourceType.startsWith('image/')) {
      final src = element.attributes['data-src'] ??
          element.attributes['data-original'] ??
          element.attributes['data-original-src'] ??
          element.attributes['data-url'] ??
          element.attributes['data-lazy-src'] ??
          element.attributes['data-lazyload'] ??
          element.attributes['data-echo'] ??
          element.attributes['data-actualsrc'] ??
          element.attributes['data-zoom-image'] ??
          element.attributes['src'] ??
          element.attributes['href'];
      if (src != null) add(src);
    }
    final srcset = element.attributes['data-srcset'] ??
        element.attributes['srcset'];
    if (srcset != null) addSrcSet(srcset);
    final style = element.attributes['style'] ?? '';
    for (final match in RegExp(r'url\(([^)]+)\)', caseSensitive: false)
        .allMatches(style)) {
      var value = match.group(1)!.trim();
      if ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'"))) {
        value = value.substring(1, value.length - 1);
      }
      add(value);
    }
  }

  void scan(dynamic value, int depth, {
    bool imageContext = false,
    Map<String, String> inheritedHeaders = const {},
  }) {
    if (depth > 10 || links.length >= 500 || value == null) return;
    if (value is String) {
      final text = value.trim()
          .replaceAll(r'\/', '/')
          .replaceAll(r'\u0026', '&')
          .replaceAll('&amp;', '&');
      if (text.isEmpty || text.startsWith('data:')) return;
      final direct = imageContext ||
          RegExp(r'^(?:https?:)?//|^(?:/|\./|\.\./)|\.(?:jpe?g|png|webp|gif|avif|bmp)(?:[?#]|$)',
              caseSensitive: false).hasMatch(text);
      if (direct && !RegExp(r'\s').hasMatch(text)) {
        add(text, headers: inheritedHeaders);
        return;
      }
      final pattern = RegExp(
        r'(?:https?:)?//[^\s<>]*\.(?:jpe?g|png|webp|gif|avif|bmp)(?:[?#][^\s<>]*)?|(?:\.\.?/|/)?[A-Za-z0-9_%./-]+\.(?:jpe?g|png|webp|gif|avif|bmp)(?:\?[^\s<>]*)?',
        caseSensitive: false,
      );
      for (final match in pattern.allMatches(text)) {
        final candidate = match.group(0)!.replaceAll(RegExp(r'["<>),;]+$'), '');
        if (candidate.isNotEmpty) add(candidate, headers: inheritedHeaders);
        if (links.length >= 500) break;
      }
      return;
    }
    if (value is List) {
      for (final item in value.take(500)) {
        scan(item, depth + 1, imageContext: imageContext,
            inheritedHeaders: inheritedHeaders);
        if (links.length >= 500) break;
      }
      return;
    }
    if (value is Map) {
      final headers = {
        ...inheritedHeaders,
        ...imageHeaders(value['headers'] ?? value['header']),
      };
      const keys = [
        'images', 'imageUrls', 'image_urls', 'pics', 'pages', 'list',
        'srcset', 'src', 'url', 'image', 'img', 'original', 'large',
        'file', 'path', 'data', 'result', 'content',
      ];
      for (final key in keys) {
        if (!value.containsKey(key)) continue;
        final isImageField = key.toLowerCase().contains('image') ||
            key == 'pics' || key == 'pages' || key == 'img' ||
            key == 'src' || key == 'srcset' || key == 'original' ||
            key == 'large';
        scan(value[key], depth + 1,
            imageContext: imageContext || isImageField,
            inheritedHeaders: headers);
        if (links.length >= 500) break;
      }
    }
  }

  var parsedJson = false;
  try {
    scan(jsonDecode(input), 0);
    parsedJson = true;
  } catch (_) {
    // HTML and JavaScript image arrays are handled below.
  }
  if (!parsedJson) {
    final decoded = input
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&');
    final pattern = RegExp(
      r'(?:https?:)?//[^\s<>]*\.(?:jpe?g|png|webp|gif|avif|bmp)(?:[?#][^\s<>]*)?|(?:\.\.?/|/)?[A-Za-z0-9_%./-]+\.(?:jpe?g|png|webp|gif|avif|bmp)(?:\?[^\s<>]*)?',
      caseSensitive: false,
    );
    for (final match in pattern.allMatches(decoded)) {
      final candidate = match.group(0)!.replaceAll(RegExp(r'["<>),;]+$'), '');
      if (candidate.isNotEmpty) add(candidate);
      if (links.length >= 500) break;
    }
  }
  return links;
}
String plainText(String input) => html.parse(input
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll('</p>', '</p>\n')).body?.text.trim() ?? input;

class ReadProgress {
  final int chapter, page, milliseconds, updatedAt;
  final double scroll;
  final double? scrollRatio;
  final bool cleared;
  bool get hasProgress=>!cleared&&(updatedAt>0||chapter>0||page>0||milliseconds>0||scroll>0);
  const ReadProgress({this.chapter = 0, this.page = 0,
    this.milliseconds = 0, this.scroll = 0, this.scrollRatio, this.updatedAt = 0,this.cleared=false});
  factory ReadProgress.fromJson(Map<String, dynamic> j) => ReadProgress(
    updatedAt: (j['updatedAt'] as num?)?.toInt() ?? 0,cleared:j['cleared']==true,
    chapter: (j['chapter'] as num?)?.toInt() ?? 0,
    page: (j['page'] as num?)?.toInt() ?? 0,
    milliseconds: (j['milliseconds'] as num?)?.toInt() ?? 0,
    scroll: (j['scroll'] as num?)?.toDouble() ?? 0,
    scrollRatio: (j['scrollRatio'] as num?)?.toDouble(),
  );
  Map<String, dynamic> toJson() => {'chapter': chapter, 'page': page,
    'milliseconds': milliseconds, 'scroll': scroll, 'updatedAt': updatedAt,'cleared':cleared,
    if (scrollRatio!=null) 'scrollRatio':scrollRatio};
}

