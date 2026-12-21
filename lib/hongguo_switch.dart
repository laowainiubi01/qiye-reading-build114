import 'dart:async';
import 'dart:convert';

import 'models.dart';
import 'request_scope.dart';

typedef StandbyMedia = Future<MediaLink> Function(bool Function() cancelled);

/// The script cannot supply a file path. This one-shot operation is created
/// by the app only after a confirmed, revision-bound episode match.
typedef StandbyFilePreparation = Future<MediaLink> Function(
    bool Function() stopped, void Function(bool downloading) stage, void Function(int bytes) bytes);

class HongguoStandbyFile extends MediaLink {
  HongguoStandbyFile(Uri episode, this._prepare) : super(episode, const {});
  StandbyFilePreparation? _prepare;

  Future<MediaLink> open(bool Function() stopped, void Function(bool) stage, void Function(int) bytes) {
    final job = _prepare;
    _prepare = null;
    if (job == null || stopped()) throw const RequestCancelled();
    return job(stopped, stage, bytes);
  }
}

/// One primary resolution can start at /player/<series> without an episode
/// id. Only the original provider may fill that gap. Never guess by position
/// in the standby directory or by a similar title.
class HongguoSwitchPlan {
  HongguoSwitchPlan._(this.series, this.number, this._video, this.deferred);
  final String series;
  final int number;
  final bool deferred;
  String _video;
  String? revision;
  String stage = 'catalog';
  bool get ready => _video.isNotEmpty;
  String get videoId => _video;
  String get token => jsonEncode({'seriesId':series,'index':number,'videoId':_video});

  static final _id = RegExp(r'^\d{4,25}$');
  static HongguoSwitchPlan? parse(String series, String raw, Uri uri) {
    final parts = uri.pathSegments;
    if (uri.scheme != 'https' || uri.host != 'hongguoduanju.com' ||
        uri.port != 443 || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (parts.length != 2 && parts.length != 3) || parts[0] != 'player' ||
        !_id.hasMatch(series) || parts[1] != series) return null;
    try {
      final input = jsonDecode(raw);
      if (input is! Map || input['seriesId'] != series) return null;
      final index = input['index'], video = input['videoId'];
      if (index is! int || index < 1 || video is! String) return null;
      if (parts.length == 2) {
        return index == 1 && video.isEmpty ? HongguoSwitchPlan._(series, 1, '', true) : null;
      }
      final id = parts[2];
      if (!_id.hasMatch(id) || (video != id && !(index == 1 && video.isEmpty))) return null;
      return HongguoSwitchPlan._(series, index, id, false);
    } on FormatException { return null; }
  }

  void confirmFirst(String seriesId, int index, String id, bool playable) {
    if (!deferred) return;
    _video = playable && seriesId == series && index == 1 && _id.hasMatch(id) ? id : '';
  }
}

/// Match IDs within the same series (a season is a separate series).
/// Neither a localized episode title nor a list position is a stable ID.
bool sameHongguoEpisode(String series, String original, String other, String revision) {
  try {
    final a = jsonDecode(original), b = jsonDecode(other);
    if (a is! Map || b is! Map || a['seriesId'] != series ||
        !RegExp(r'^\d{4,25}$').hasMatch(series) ||
        a['videoId'] is! String || !RegExp(r'^\d{4,25}$').hasMatch(a['videoId']) ||
        b['qiyeGuo'] != revision || revision.isEmpty ||
        b['dramaId'] != 'hongguo:$series' || b['chapter'] is! Map) return false;
    final ch = b['chapter'] as Map;
    return ch['id'] == 'hongguo:$series:${a['videoId']}' &&
        ch['source'] == 'hongguo' && ch['mediaType'] != 'audio' &&
        a['index'] is int && a['index'] > 0 && ch['currentEpisode'] == a['index'];
  } on FormatException {
    return false;
  }
}

// The SDK separately marks a new empty result and an inherited local wait.
// A server Retry-After can also be 5s. Never infer permission from duration.
Duration? hongguoLocalWait(String code, Map<String, Object?> evidence) {
  if (code != 'hongguo-model-anonymous_limited' || evidence['speculative'] != false) return null;
  final ms = evidence['retryAfterMs'];
  if (ms is! int || ms < 0 || ms > 5000) return null;
  final fresh = evidence['coolingDown'] == false && evidence['localEmptyCooldown'] == true &&
      evidence['cachedLocalEmpty'] != true && ms == 5000;
  final cached = evidence['coolingDown'] == true && evidence['cachedLocalEmpty'] == true &&
      evidence['localEmptyCooldown'] != true;
  if (!fresh && !cached) return null;
  final rows = evidence['attempts'];
  if (rows is! List || rows.length < 2 || rows.length > 4 ||
      !rows.every((row) => row is Map && row['outcome'] == 'empty' &&
          row['httpStatus'] == 200 && row['responseBytes'] == 0)) return null;
  return Duration(milliseconds: ms);
}

bool localEmptyHongguo(String code, Map<String, Object?> evidence) =>
    evidence['coolingDown'] == false && hongguoLocalWait(code, evidence) != null;

bool recoverableHongguo(String code, Map<String, Object?> diagnostics) {
  if (hongguoLocalWait(code, diagnostics) != null) return true;
  if (diagnostics['coolingDown'] == true ||
      (num.tryParse('${diagnostics['retryAfterMs']}') ?? 0) > 0) return false;
  final attempts = diagnostics['attempts'];
  if (attempts is List && attempts.whereType<Map>().any((a) =>
      const {401, 402, 403, 429, 451}.contains(a['httpStatus']))) return false;
  return RegExp(r'^hongguo-(?:(?:model|aux-model|media|client)-(?:timeout|transport)|media-http-50[0234])$')
      .hasMatch(code);
}

/// Only the foreground may start one standby. Never replace a progressing
/// download or remux just because it takes longer than the network budget.
Future<MediaLink> firstHongguoMedia({
  required Future<MediaLink> Function(bool Function() stopped, void Function() progress) primary,
  required StandbyMedia standby,
  void Function()? onStandbyTimeout,
  bool Function()? canStart,
  Future<MediaLink> Function(HongguoStandbyFile, bool Function())? prepareFile,
  required bool Function() cancelled,
  required bool Function(Object) retryable,
  required Future<void> Function(MediaLink) release,
  Duration slow = const Duration(milliseconds: 1800),
  Duration limit = const Duration(milliseconds: 3500),
}) {
  final result = Completer<MediaLink>();
  bool stopped() => result.isCompleted || cancelled();
  late final Timer delay;
  var started = false, expired = false, exhausted = false;
  HongguoStandbyFile? pendingFile;
  Object? primaryFailure;
  StackTrace? trace;
  void fail(Object error, StackTrace stack) {
    if (!result.isCompleted) result.completeError(error, stack);
  }
  void accept(MediaLink link) {
    if (stopped()) {
      unawaited(release(link));
      if (!result.isCompleted) fail(const RequestCancelled(), StackTrace.current);
    } else {
      result.complete(link);
    }
  }
  void reject(Object error, StackTrace stack) {
    if (error is TimeoutException && !stopped()) onStandbyTimeout?.call();
    exhausted = expired = true;
    if (primaryFailure != null) fail(primaryFailure!, trace!);
  }
  void preparePending() {
    final file = pendingFile;
    if (file == null || primaryFailure == null || result.isCompleted) return;
    pendingFile = null;
    final open = prepareFile;
    if (open == null || stopped()) {
      fail(primaryFailure!, trace!);
      return;
    }
    // The 3.5s budget covers module resolution, not downloading a movie.
    // A slow primary alone never authorizes a second file transfer.
    Future<MediaLink>.sync(() => open(file, stopped)).then<void>(accept, onError: reject);
  }
  void start() {
    if (started || stopped()) return;
    started = true;
    Future<MediaLink>.sync(() => standby(() => expired || stopped()))
        .timeout(limit).then<void>((media) {
      if (media is HongguoStandbyFile) {
        pendingFile = media;
        preparePending();
      } else {
        accept(media);
      }
    }, onError: reject);
  }
  delay = Timer(slow, () {
    if (canStart?.call() != false) start();
  });
  Future<MediaLink>.sync(() => primary(stopped, () => delay.cancel()))
      .then<void>(accept, onError: (Object error, StackTrace stack) {
    if (result.isCompleted) return;
    delay.cancel();
    if (cancelled() || exhausted || !retryable(error) || canStart?.call() == false) {
      fail(error, stack);
      return;
    }
    primaryFailure = error;
    trace = stack;
    start();
    preparePending();
  });
  return result.future.whenComplete(() => delay.cancel());
}

/// A complete public result needs no slow backfill on platforms that prefer
/// its episode ordering. Incomplete or ambiguous lists still await the SDK.
bool completeHongguoDirectory(Map<String, dynamic>? web, String id) {
  final items = web?['list'];
  if (items is! List || items.length != 1 || items.first is! Map) return false;
  final row = items.first as Map, lanes = row['qiye_lanes'];
  if (row['vod_id'] != id || '${row['vod_name'] ?? ''}'.trim().isEmpty ||
      lanes is! List || lanes.length != 1 || lanes.first is! Map) return false;
  final episodes = lanes.first['episodes'];
  if (episodes is! List || episodes.isEmpty || episodes.length > 10000 ||
      episodes.length < 2 || row['vod_remarks'] != '${episodes.length}集') return false;
  final seen = <String>{};
  for (var i = 0; i < episodes.length; i++) {
    final e = episodes[i];
    if (e is! Map || e['token'] is! String) return false;
    try {
      final token = jsonDecode(e['token']);
      if (token is! Map || token['seriesId'] != id || token['index'] != i + 1 ||
          token['videoId'] is! String || !RegExp(r'^\d{4,25}$').hasMatch(token['videoId']) ||
          !seen.add(token['videoId'])) return false;
    } on FormatException { return false; }
  }
  return true;
}

/// Cache short-lived directory results, never signed media URLs.
class HongguoStandbyCache<T> {
  final _entries = <String, ({DateTime until, Future<T> job})>{};
  final _failed = <String, DateTime>{};
  bool cooling(String key) => _failed[key]?.isAfter(DateTime.now()) == true;
  void backoff(String key) {
    _entries.remove(key);
    _failed[key] = DateTime.now().add(const Duration(seconds: 45));
    while (_failed.length > 12) { _failed.remove(_failed.keys.first); }
  }
  Future<T> load(String key, Future<T> Function() fetch) async {
    if (cooling(key)) throw const FormatException('备用线路暂不可用');
    final now = DateTime.now();
    _entries.removeWhere((_, row) => !row.until.isAfter(now));
    final active = _entries[key];
    if (active != null) return active.job;
    final job = Future<T>.sync(fetch).timeout(const Duration(seconds: 3));
    _entries[key] = (until: now.add(const Duration(seconds: 90)), job: job);
    while (_entries.length > 4) { _entries.remove(_entries.keys.first); }
    try { return await job; }
    catch (_) {
      if (identical(_entries[key]?.job, job)) backoff(key);
      rethrow;
    }
  }
}
