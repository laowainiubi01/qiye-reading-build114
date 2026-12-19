import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qread_plus/hongguo_playback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in [
    (size: 1024, encryption: 'cenc-aes-ctr', code: 'hongguo-media-authorization'),
    (size: 25 * 1024 * 1024, encryption: 'cenc-aes-ctr', code: 'hongguo-media-authorization'),
    (size: 96 * 1024 * 1024 + 1, encryption: 'cenc-aes-ctr', code: 'hongguo-media-size'),
    (size: 1024, encryption: 'unsupported', code: 'hongguo-media-format'),
  ]) {
    test('native media diagnostics distinguish ${scenario.code}', () async {
      const channel = MethodChannel('dev.openhongguo/flutter');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const id = '7101000000000000003';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createClient') return '{"id":1}';
        return jsonEncode({'result': {
          'playback': {'episode_id': id, 'protected': true, 'streams': [{
            'url': 'https://media.example/fixture.mp4', 'codec': 'h264',
            'size': scenario.size, 'protected': true, 'encryption': scenario.encryption,
          }]},
          'contentKeyError': {'code': 'AUTHENTICATION_REQUIRED', 'message': 'fixture'},
        }});
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await expectLater(HongguoPlayback.prepare(HongguoEpisodeLink(
        Uri.https('hongguoduanju.com', '/player/7001000000000000001/$id')), () => false),
        throwsA(isA<HongguoPlaybackFailure>()
          .having((e) => e.code, 'code', scenario.code)
          .having((e) => e.diagnostics['media'], 'media evidence', isA<Map>())));
    });
  }

  test('prefetch mode and recovery evidence survive the native binding', () async {
    const channel = MethodChannel('dev.openhongguo/flutter');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const id = '7101000000000000003';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createClient') return '{"id":1}';
      final request = call.arguments as Map;
      expect(request['method'], 'resolvePlayback');
      expect(jsonDecode(request['args'] as String), [
        id, true, null, Platform.isAndroid ? 'compatible-video' : 'compatible-mp4',
      ]);
      return jsonEncode({'error': {
        'code': 'ANONYMOUS_LIMITED', 'message': 'empty', 'retryAfterMs': 5000,
        'diagnostics': {
          'attempts': [{'route': 'mobile-v5', 'httpStatus': 200, 'responseBytes': 0,
            'elapsedMs': 42, 'outcome': 'empty', 'url': 'private-url'}],
          'speculative': true, 'coolingDown': true, 'retryAfterMs': 5000,
          'device_id': 'private-device',
        },
      }});
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Map<String, Object?>? diagnostic;
    await expectLater(HongguoPlayback.prepare(HongguoEpisodeLink(
      Uri.https('hongguoduanju.com', '/player/7001000000000000001/$id')),
      () => false, directOnly: true, onResolution: (value) => diagnostic = value),
      throwsA(isA<HongguoPlaybackFailure>()
        .having((e) => e.code, 'code', 'hongguo-model-anonymous_limited')
        .having((e) => e.toString(), 'message', contains('5 秒'))));
    expect(diagnostic!['speculative'], isTrue);
    expect(diagnostic!['coolingDown'], isTrue);
    expect((diagnostic!['attempts'] as List).single['outcome'], 'empty');
    expect(jsonEncode(diagnostic), isNot(contains('private')));
  });
}
