import 'dart:async';

import 'hongguo_source_policy.dart';

/// Shares only running requests. Completed URLs and failed futures are removed.
class HongguoRequestPool<T> {
  final _pending = <Object, Future<T>>{};

  Future<T> run(Object key, Future<T> Function() request) async {
    final running = _pending[key];
    if (running != null) return running;
    final task = Future<T>.sync(request);
    _pending[key] = task;
    try {
      return await task;
    } finally {
      if (identical(_pending[key], task)) _pending.remove(key);
    }
  }
}

/// Allowlisted protocol evidence only; never retain URLs or response bodies.
Map<String, Object?> hongguoModelDiagnostic(Map<String, dynamic> input) {
  int number(Object? value, [int maximum = 86400000]) =>
      value is num && value.isFinite ? value.toInt().clamp(0, maximum) : 0;
  final attempts = <Map<String, Object?>>[];
  final raw = input['attempts'];
  if (raw is List) {
    for (final item in raw.take(4)) {
      if (item is! Map ||
          !HongguoSourcePolicy.routeNames.contains(item['route']))
        continue;
      final outcome = item['outcome'];
      attempts.add({
        'route': item['route'],
        'httpStatus': number(item['httpStatus'], 599),
        'responseBytes': number(item['responseBytes'], 8 * 1024 * 1024),
        'elapsedMs': number(item['elapsedMs']),
        'outcome':
            outcome is String && RegExp(r'^[a-z_0-9]{1,32}$').hasMatch(outcome)
            ? outcome
            : 'unknown',
      });
    }
  }
  return input.isEmpty
      ? const {}
      : {
          if (input['policyRevision'] case final String revision when RegExp(r'^[a-zA-Z0-9._-]{1,80}$').hasMatch(revision)) 'policyRevision': revision,
          'attempts': attempts,
          'speculative': input['speculative'] == true,
          'coolingDown': input['coolingDown'] == true,
          if (input['localEmptyCooldown'] == true) 'localEmptyCooldown': true,
          if (input['cachedLocalEmpty'] == true) 'cachedLocalEmpty': true,
          'retryAfterMs': number(input['retryAfterMs']),
          if (input['media'] is Map) 'media': {
            for (final field in ['streamCount', 'usableStreams', 'singleFileStreams',
              'withinSizeLimitStreams', 'maxBytes'])
              field: number((input['media'] as Map)[field], 1024 * 1024 * 1024),
            'contentKeyPresent': (input['media'] as Map)['contentKeyPresent'] == true,
            if ((input['media'] as Map)['contentKeyError'] case final String code
                when RegExp(r'^[A-Z_]{1,40}$').hasMatch(code)) 'contentKeyError': code,
          },
        };
}

class PlaybackFailureJournal {
  final _events = <Map<String, Object?>>[];
  List<Map<String, Object?>> get events => List.unmodifiable(_events);
  Map<String, Object?>? get last => _events.lastOrNull;

  void record({
    required String stage,
    required String code,
    required int episode,
    required int resumeMs,
    required DateTime at,
    Map<String, Object?> model = const {},
  }) {
    _events.add(
      Map.unmodifiable({
        'stage': stage,
        'code': code,
        'episode': episode,
        'resumeMs': resumeMs,
        'at': at.toUtc().toIso8601String(),
        if (model.isNotEmpty) 'hongguoModel': hongguoModelDiagnostic(model),
      }),
    );
    if (_events.length > 8) _events.removeAt(0);
  }
}
