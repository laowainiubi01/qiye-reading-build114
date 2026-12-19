import 'dart:convert';

import 'package:http/http.dart' as http;

import 'direct_media.dart';
import 'models.dart';
import 'request_scope.dart';
import 'source_package.dart';
import 'guo_module_media.dart';

bool videoHttpUri(Uri uri) =>
    (uri.scheme == 'http' || uri.scheme == 'https') &&
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty &&
    uri.host != sourcePackageHost;

const _credentials = {'cookie', 'authorization', 'proxy-authorization'};

class OfficialVideoEpisode implements Exception {
  const OfficialVideoEpisode(this.url, [this.message, this.playbackPolicy = const {}]);
  final Map<String, dynamic> playbackPolicy;
  final Uri url;
  final String? message;
  @override
  String toString() => message ?? '该集使用红果官网播放器，请在官网观看';
}

Map<String, String> videoHeaders(dynamic raw) {
  if (raw is String) {
    try {
      raw = jsonDecode(raw);
    } on FormatException {
      return {};
    }
  }
  const names = {
    'user-agent': 'User-Agent',
    'referer': 'Referer',
    'cookie': 'Cookie',
    'authorization': 'Authorization',
  };
  final result = <String, String>{};
  if (raw is Map) {
    raw.forEach((key, value) {
      final name = '$key'.trim().toLowerCase();
      if (value != null &&
          RegExp(r"^[a-z0-9!#$%&'*+.^_`|~-]+$").hasMatch(name) &&
          !RegExp(r'[\r\n\x00]').hasMatch('$value')) {
        result[names[name] ?? name] = '$value';
      }
    });
  }
  return result;
}

Map<String, String> videoHeadersFor(
  Map<String, String> headers,
  Uri from,
  Uri to,
) => videoHeaders(headers)
  ..removeWhere(
    (key, _) =>
        (!videoHttpUri(from) ||
            !videoHttpUri(to) ||
            from.origin != to.origin) &&
        _credentials.contains(key.toLowerCase()),
  );

MediaLink _mediaLink(Uri uri, Map<String, String> headers, [Map<String, dynamic> metadata = const {}]) {
  final hint = '${metadata['format'] ?? metadata['contentType'] ?? metadata['mimeType'] ?? ''}'
      .split(';').first.trim().toLowerCase();
  final path = uri.path.toLowerCase();
  final format = switch (hint) {
    'hls' || 'm3u8' || 'application/vnd.apple.mpegurl' || 'application/x-mpegurl' => MediaStreamFormat.hls,
    'mp4' || 'video/mp4' => MediaStreamFormat.mp4,
    'dash' || 'mpd' || 'application/dash+xml' => MediaStreamFormat.dash,
    _ when path.endsWith('.m3u8') => MediaStreamFormat.hls,
    _ when path.endsWith('.mp4') => MediaStreamFormat.mp4,
    _ when path.endsWith('.mpd') => MediaStreamFormat.dash,
    _ => MediaStreamFormat.unknown,
  };
  final raw = metadata['expiresAt'] ?? metadata['expires_at'] ?? metadata['expires'];
  final epoch = int.tryParse('$raw');
  final expiry = epoch != null
      ? epoch >= 1000000000 && epoch <= 253402300799999
        ? DateTime.fromMillisecondsSinceEpoch(epoch < 1000000000000 ? epoch * 1000 : epoch, isUtc: true)
        : null
      : raw is String ? DateTime.tryParse(raw) : null;
  final portraitRatio = metadata['portraitContentRatio'];
  return MediaLink(uri, headers, format: format, expiresAt: expiry,
    primeNativeFirstFrame: format == MediaStreamFormat.hls && metadata['primeNativeFirstFrame'] == true,
    portraitContentRatio: portraitRatio is num && portraitRatio >= .46 && portraitRatio <= .75
      ? portraitRatio.toDouble() : null);
}

/// Normalizes engine and TVBox parser results into the player's existing URL
/// and header contract. Parsers are bounded and media is fetched by the player.
class VideoPlaybackResolver {
  const VideoPlaybackResolver(this.client, {this.scope});
  final http.Client client;
  final RequestScope? scope;

  void _check() {
    if (scope?.cancelled == true) throw const RequestCancelled();
  }

  static bool _enabled(dynamic value) =>
      value == true || value == 1 || value == '1' || value == 'true';

  static Map<String, dynamic> result(dynamic raw, [int depth = 0]) {
    if (depth > 6 || raw == null) return {};
    if (raw is String) {
      final value = raw.trim();
      if (value.isEmpty) return {};
      if ('{["'.contains(value[0])) {
        try {
          return result(jsonDecode(value), depth + 1);
        } on FormatException {
          return {};
        }
      }
      return {'url': value};
    }
    if (raw is List) {
      Map<String, dynamic>? relative;
      for (final item in raw.take(50)) {
        final found = result(item, depth + 1), url = found['url'];
        if (url is! String) continue;
        if (RegExp(
          r'^(?:https?://|/|\.{1,2}/)',
          caseSensitive: false,
        ).hasMatch(url))
          return found;
        if (item is Map || !RegExp(r'\s').hasMatch(url) && url.contains('.'))
          relative ??= found;
      }
      return relative ?? {};
    }
    if (raw is! Map) return {};
    final metadata = Map<String, dynamic>.from(raw);
    metadata.remove('url');
    for (final key in [
      'url',
      'src',
      'playUrl',
      'play_url',
      'videoUrl',
      'video_url',
      'resourceUrl',
      'link',
      'file',
      'urls',
      'data',
      'result',
    ]) {
      final found = result(raw[key], depth + 1);
      if (found['url'] != null) {
        return {
          ...metadata,
          ...found,
          'headers': {
            ...videoHeaders(raw['headers'] ?? raw['header']),
            ...videoHeaders(found['headers'] ?? found['header']),
          },
        };
      }
    }
    return metadata;
  }

  Future<MediaLink> resolve(
    dynamic raw, {
    required Uri base,
    String flag = '',
    List<dynamic> parsers = const [],
    Map<String, String> Function(Uri)? headersFor,
    Future<Map<String, String>> Function(Uri)? sessionHeaders,
    GuoMediaKeyLoader? moduleKeyLoader,
    GuoSingleFileHandler? moduleSingleFile,
    bool inspect = false,
  }) async {
    _check();
    final data = result(raw);
    final official = data['officialEpisode'];
    if (official is String) {
      final url = Uri.tryParse(official);
      if (url != null && url.scheme == 'https' && url.host == 'hongguoduanju.com' &&
          url.port == 443 && url.userInfo.isEmpty && !url.hasQuery && !url.hasFragment &&
          RegExp(r'^/player/\d{1,32}(?:/\d{1,32})?$').hasMatch(url.path)) {
        throw OfficialVideoEpisode(url);
      }
      throw const FormatException('官网剧集地址无效');
    }
    if (data['url'] == null) throw const FormatException('播放规则没有返回媒体地址');
    final playBase = data['baseUrl'] is String
        ? base.resolve(data['baseUrl'] as String)
        : base;
    final link = parseMediaLink(data['url'] as String, base: playBase);
    if (!videoHttpUri(link.uri))
      throw const FormatException('播放规则没有返回有效的 HTTP / HTTPS 地址');
    final inherited = videoHeaders({
      ...videoHeaders(headersFor?.call(link.uri)),
      ...videoHeaders(await sessionHeaders?.call(link.uri)),
      ...videoHeaders(link.headers),
      ...videoHeaders(data['headers'] ?? data['header']),
    });
    _check();
    final needsParser = _enabled(data['jx']) || _enabled(data['parse']);
    if(data['qiye_module_media'] case final Map media){
      return GuoModuleMedia.prepare(Map<String,dynamic>.from(media),link.uri,inherited,
        source:base,loadKey:moduleKeyLoader,singleFile:moduleSingleFile);
    }
    if (directMediaUri(link.uri, MediaKind.drama) ||
        (!inspect && !needsParser)) {
      return _mediaLink(link.uri, inherited, data);
    }
    if (needsParser) {
      for (final parser in parsers.take(20).whereType<Map>()) {
        final flags = parser['flags'] ?? parser['flag'];
        if (flags is List && flags.isNotEmpty && !flags.contains(flag))
          continue;
        if (flags is String &&
            flags.isNotEmpty &&
            !flags.split(RegExp(r'[,|#]')).contains(flag))
          continue;
        try {
          final media = await _parse(parser, link.uri, inherited, headersFor);
          if (media != null) return media;
        } on RequestCancelled {
          rethrow;
        } on Exception {
          _check();
        }
      }
    }
    final resolved = await DirectMediaResolver(client).resolve(
      '${link.uri}',
      base: link.uri,
      kind: MediaKind.drama,
      headers: inherited,
      scope: scope,
    );
    return _mediaLink(resolved.uri, videoHeaders(resolved.headers), resolved.uri == link.uri ? data : const {});
  }

  Future<MediaLink?> _parse(
    Map parser,
    Uri target,
    Map<String, String> headers,
    Map<String, String> Function(Uri)? headersFor,
  ) async {
    final type = '${parser['type'] ?? 0}';
    final prefix = '${parser['url'] ?? ''}';
    if (prefix.isEmpty || (type != '0' && type != '1')) return null;
    final encoded = Uri.encodeComponent('$target');
    final url = Uri.tryParse(
      prefix.contains('{url}')
          ? prefix.replaceAll('{url}', encoded)
          : '$prefix$encoded',
    );
    if (url == null || !videoHttpUri(url)) return null;
    final ext = parser['ext'];
    final parserHeaders = videoHeaders(
      parser['headers'] ??
          parser['header'] ??
          (ext is Map ? ext['header'] ?? ext['headers'] : null),
    );
    if (type == '0') {
      final media = await DirectMediaResolver(client).resolve(
        '$url',
        base: url,
        kind: MediaKind.drama,
        headers: parserHeaders,
        scope: scope,
      );
      return _mediaLink(
        media.uri,
        videoHeaders({
          ...videoHeadersFor(headers, target, media.uri),
          ...media.headers,
        }),
      );
    }
    final request = http.AbortableRequest(
      'GET',
      url,
      abortTrigger: scope?.abortTrigger,
    )..followRedirects = false;
    request.headers.addAll(parserHeaders);
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 12));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.stream.listen((_) {}).cancel();
      return null;
    }
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 12),
    )) {
      if (bytes.length + chunk.length > 1024 * 1024) return null;
      bytes.addAll(chunk);
    }
    final parsed = result(utf8.decode(bytes, allowMalformed: true));
    if (parsed['url'] == null ||
        _enabled(parsed['parse']) ||
        _enabled(parsed['jx']))
      return null;
    final media = parseMediaLink(parsed['url'] as String, base: url);
    if (!videoHttpUri(media.uri) ||
        media.uri == target && !directMediaUri(media.uri, MediaKind.drama))
      return null;
    _check();
    return _mediaLink(
      media.uri,
      videoHeaders({
        ...videoHeadersFor(headers, target, media.uri),
        ...videoHeaders(headersFor?.call(media.uri)),
        ...videoHeaders(media.headers),
        ...videoHeaders(parsed['headers'] ?? parsed['header']),
      }),
      parsed,
    );
  }
}
