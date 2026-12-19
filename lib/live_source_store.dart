import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'backend.dart';
import 'source_package.dart';
import 'web_bridge.dart';

class LiveChannel {
  final String id, name, group, logo, url;
  final Map<String, String> headers;
  const LiveChannel(
    this.id,
    this.name,
    this.url, {
    this.group = '未分组',
    this.logo = '',
    this.headers = const {},
  });
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'group': group,
    'logo': logo,
    'headers': headers,
  };
  factory LiveChannel.fromJson(Map v) => LiveChannel(
    '${v['id']}',
    '${v['name']}',
    '${v['url']}',
    group: '${v['group'] ?? '未分组'}',
    logo: '${v['logo'] ?? ''}',
    headers: Map<String, String>.from(v['headers'] ?? {}),
  );
}

List<LiveChannel> parseLivePlaylist(
  String text, {
  Uri? base,
  String sourceId = '',
  String name = '直播频道',
  Map<String, String> headers = const {},
}) {
  if (utf8.encode(text).length > 4 * 1024 * 1024)
    throw const FormatException('直播列表最大 4MB');
  final result = <LiveChannel>[], seen = <String>{};
  var title = '', group = '未分组', logo = '';
  var channelHeaders = <String, String>{};
  void add(String raw, {String? label}) {
    var url = raw.trim();
    final pipe = url.indexOf('|');
    if (pipe > 0) {
      final suffix = url.substring(pipe + 1);
      url = url.substring(0, pipe);
      for (final e in Uri.splitQueryString(suffix).entries) {
        channelHeaders[e.key.toLowerCase()] = e.value;
      }
    }
    url = url.replaceFirst(RegExp(r'\$[^/]*$'), '');
    final uri = (base ?? Uri()).resolve(url);
    if (!['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty)
      return;
    final display = (label ?? title).trim();
    final id = sha256
        .convert(
          utf8.encode(
            '$sourceId\u0000$uri\u0000${display.isEmpty ? name : display}',
          ),
        )
        .toString()
        .substring(0, 24);
    if (seen.add(id))
      result.add(
        LiveChannel(
          id,
          display.isEmpty ? name : display,
          uri.toString(),
          group: group,
          logo: logo,
          headers: {...headers, ...channelHeaders},
        ),
      );
    title = '';
    logo = '';
    channelHeaders = {};
  }

  if (RegExp(
    r'#EXT-X-(?:TARGETDURATION|MEDIA-SEQUENCE|STREAM-INF|PART)',
  ).hasMatch(text)) {
    if (base == null) throw const FormatException('这是播放清单，请导入对应的直播地址');
    final id = sha256
        .convert(utf8.encode('$sourceId\u0000$base'))
        .toString()
        .substring(0, 24);
    return [LiveChannel(id, name, base.toString(), headers: headers)];
  }
  final raw = text.trim();
  if (raw.startsWith('[') || raw.startsWith('{')) {
    final data = jsonDecode(raw);
    void visit(dynamic value, String inheritedGroup) {
      if (value is List) {
        for (final item in value) {
          visit(item, inheritedGroup);
        }
        return;
      }
      if (value is! Map) return;
      final label = '${value['name'] ?? value['title'] ?? name}';
      final nested =
          value['channels'] ??
          value['lives'] ??
          value['data'] ??
          value['groups'];
      if (nested is List) {
        visit(nested, label);
        return;
      }
      group = '${value['group'] ?? inheritedGroup}';
      final urls = value['urls'] ?? value['url'];
      for (final item in urls is List ? urls : [urls]) {
        if (item != null) {
          title = label;
          add('$item', label: label);
        }
      }
    }

    visit(data, '未分组');
    return result;
  }
  for (final rawLine
      in text.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTINF:')) {
      final attrs = <String, String>{};
      for (final m in RegExp('([\\w-]+)="([^"]*)"').allMatches(line)) {
        attrs[m[1]!.toLowerCase()] = m[2]!;
      }
      // Commas in quoted attribute values must not split the display name.
      final match = RegExp(r',(?=(?:[^"]*"[^"]*")*[^"]*$)').firstMatch(line);
      title = match == null
          ? (attrs['tvg-name'] ?? '')
          : line.substring(match.start + 1).trim();
      group = attrs['group-title'] ?? group;
      logo = attrs['tvg-logo'] == null
          ? ''
          : (base ?? Uri()).resolve(attrs['tvg-logo']!).toString();
      continue;
    }
    if (line.startsWith('#EXTGRP:')) {
      group = line.substring(8).trim();
      continue;
    }
    if (line.startsWith('#EXTVLCOPT:')) {
      final parts = line.substring(11).split('=');
      if (parts.length > 1) {
        var key = parts.first;
        key = key == 'http-user-agent'
            ? 'user-agent'
            : key == 'http-referrer' || key == 'http-referer'
            ? 'referer'
            : key;
        channelHeaders[key] = parts.skip(1).join('=');
      }
      continue;
    }
    if (line.startsWith('#')) continue;
    if (line.endsWith(',#genre#')) {
      group = line.substring(0, line.length - 8);
      continue;
    }
    final comma = line.indexOf(',');
    if (comma > 0 && !line.startsWith('http')) {
      final display = line.substring(0, comma).trim();
      for (final url
          in line.substring(comma + 1).split(RegExp(r'#(?=https?://)'))) {
        add(url, label: display);
      }
    } else {
      add(line);
    }
    if (result.length >= 8000) break;
  }
  return result;
}

class LiveStore {
  final String scope;
  const LiveStore(this.scope);
  String get key => 'qiye.live.v1.$scope';
  Future<List<Map<String, dynamic>>> sources() async {
    try {
      return (jsonDecode(
                (await SharedPreferences.getInstance()).getString(key) ?? '[]',
              )
              as List)
          .whereType<Map>()
          .map((v) => Map<String, dynamic>.from(v))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> save(List<Map<String, dynamic>> rows) async =>
      (await SharedPreferences.getInstance()).setString(key, jsonEncode(rows));
  static final _imports = <String, Future<void>>{};
  Future<List<Map<String, dynamic>>> addImported(
    List<Map<String, dynamic>> rows,
  ) async {
    final previous = _imports[scope] ?? Future<void>.value();
    final release = Completer<void>();
    _imports[scope] = release.future;
    await previous;
    try {
      final merged = {
        for (final source in await sources()) '${source['id']}': source,
      };
      for (final row in rows) {
        merged['${row['id']}'] = row;
      }
      final result = merged.values.toList();
      await save(result);
      return result;
    } finally {
      release.complete();
      if (identical(_imports[scope], release.future)) _imports.remove(scope);
    }
  }

  Future<List<LiveChannel>> cached(String id) async {
    try {
      return (jsonDecode(
                (await SharedPreferences.getInstance()).getString(
                      '$key.channels.$id',
                    ) ??
                    '[]',
              )
              as List)
          .whereType<Map>()
          .map(LiveChannel.fromJson)
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<List<LiveChannel>> channels(
    Map<String, dynamic> source, {
    http.Client? client,
  }) async {
    final own = client == null;
    client ??= http.Client();
    var text = '${source['content'] ?? ''}';
    Uri? base;
    final storedBase = Uri.tryParse('${source['base'] ?? ''}');
    if (storedBase?.hasAuthority == true &&
        storedBase!.host != sourcePackageHost)
      base = storedBase;
    final headers = Map<String, String>.from(source['headers'] ?? {}),
        url = '${source['url'] ?? ''}';
    try {
      if (url.isNotEmpty) {
        base = Uri.parse(url);
        final request = http.Request('GET', base)..headers.addAll(headers);
        final streamed = await client
            .send(request)
            .timeout(const Duration(seconds: 20));
        final mime = streamed.headers['content-type'] ?? '';
        if (mime.startsWith('video/') ||
            mime.startsWith('audio/') ||
            RegExp(r'\.(?:mp4|flv|ts)(?:[?#]|$)').hasMatch(url)) {
          await streamed.stream.listen((_) {}).cancel();
          final id = sha256
              .convert(utf8.encode('${source['id']}\u0000$url'))
              .toString()
              .substring(0, 24);
          final rows = [
            LiveChannel(id, '${source['name']}', url, headers: headers),
          ];
          await (await SharedPreferences.getInstance()).setString(
            '$key.channels.${source['id']}',
            jsonEncode(rows.map((v) => v.toJson()).toList()),
          );
          return rows;
        }
        final bytes = <int>[];
        await for (final part in streamed.stream.timeout(
          const Duration(seconds: 20),
        )) {
          bytes.addAll(part);
          if (bytes.length > 4 * 1024 * 1024)
            throw const FormatException('直播列表最大 4MB');
        }
        final response = http.Response.bytes(
          bytes,
          streamed.statusCode,
          headers: streamed.headers,
        );
        if (response.statusCode >= 400)
          throw FormatException('直播源 HTTP ${response.statusCode}');
        if (response.bodyBytes.length > 4 * 1024 * 1024)
          throw const FormatException('直播列表最大 4MB');
        try {
          text = utf8.decode(response.bodyBytes);
        } catch (_) {
          text = const GbkCodec(allowInvalid: true).decode(response.bodyBytes);
        }
        if (RegExp(r'^https?://', caseSensitive: false).hasMatch(text.trim()))
          base = Uri.parse(url);
      }
      final rows = parseLivePlaylist(
        text,
        base: base,
        sourceId: '${source['id']}',
        name: '${source['name']}',
        headers: headers,
      );
      if (rows.isEmpty)
        throw const FormatException('直播列表中没有可播放的 HTTP / HTTPS 频道');
      await (await SharedPreferences.getInstance()).setString(
        '$key.channels.${source['id']}',
        jsonEncode(rows.map((v) => v.toJson()).toList()),
      );
      return rows;
    } finally {
      if (own) client.close();
    }
  }

  Future<List<Map<String, dynamic>>> sync(QiyeWebBridge web) async {
    final saved = await sources();
    for (final source in saved.where((s) => s['pendingSync'] == true)) {
      try {
        final data = await web.request(
          'app/live/source',
          body: {
            'clientId': source['id'],
            'name': source['name'],
            'url': source['url'],
            'content': source['content'],
            'headers': source['headers'],
          },
        );
        source['id'] = (data['item'] as Map)['id'];
        source['scope'] = 'private';
        source['pendingSync'] = false;
      } catch (_) {
        /* It remains a usable local source while the server is offline. */
      }
    }
    final data = await web.request('app/live/sources');
    final local = saved
        .where((s) => '${s['id']}'.startsWith('local:'))
        .toList();
    final rows = [
      ...local,
      ...(data['items'] as List).whereType<Map>().map(
        (v) => Map<String, dynamic>.from(v),
      ),
    ];
    if (await Prefs.currentScope() == scope) await save(rows);
    return rows;
  }
}
