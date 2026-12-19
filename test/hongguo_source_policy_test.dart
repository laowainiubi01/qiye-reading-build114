import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openhongguo/openhongguo.dart' as sdk;
import 'package:qread_plus/hongguo_source_policy.dart';
import 'package:qread_plus/film_backend.dart';
import 'package:qread_plus/backend.dart';
import 'package:qread_plus/source_bank.dart';
import 'package:qread_plus/models.dart';
import 'package:qread_plus/source_package.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('exact mounted stock v1 uses the four packaged routes, edited policies survive', () async {
    SharedPreferences.setMockInitialValues({});
    const old = r'''{
  "schema": 1,
  "revision": "hongguo-ipa-74532-20261217",
  "routes": [
    {
      "name": "video-tab",
      "path": "/reading/bookapi/video_tab/multi_video_model/v1/",
      "method": "GET",
      "signer": "v5",
      "parser": "tab",
      "query": [
        [
          "aid",
          "8662"
        ],
        [
          "app_name",
          "novelread"
        ],
        [
          "version_code",
          "74532"
        ],
        [
          "version_name",
          "7.4.5.32"
        ],
        [
          "channel",
          "vivo_8662_64"
        ],
        [
          "device_platform",
          "android"
        ],
        [
          "device_type",
          "PGT-AN10"
        ],
        [
          "os_version",
          "12"
        ],
        [
          "update_version_code",
          "74532"
        ],
        [
          "video_id",
          "{episodeId}"
        ],
        [
          "video_id_type",
          "0"
        ],
        [
          "device_level",
          "1"
        ],
        [
          "need_all_video_definition",
          "1"
        ],
        [
          "need_mp4_align",
          "0"
        ],
        [
          "use_os_player",
          "0"
        ],
        [
          "video_platform",
          "1024"
        ],
        [
          "source",
          "0"
        ],
        [
          "from_video_id",
          ""
        ]
      ],
      "headers": {
        "Accept": "application/json",
        "User-Agent": "com.phoenix.read/74532 (Linux; U; Android 12; zh_CN_#Hans; PGT-AN10; Build/V417IR;tt-ok/3.12.13.20)"
      },
      "origin": "https://api5-normal-sinfonlinea.fqnovel.com",
      "medusaField21": 312,
      "medusaProfile": "device-v1"
    },
    {
      "name": "mobile-v5",
      "path": "/novel/player/multi_video_model/player/v1",
      "method": "POST",
      "signer": "v5",
      "parser": "mobile",
      "query": [
        [
          "aid",
          "8662"
        ],
        [
          "app_name",
          "novelread"
        ],
        [
          "version_code",
          "74532"
        ],
        [
          "version_name",
          "7.4.5.32"
        ],
        [
          "channel",
          "vivo_8662_64"
        ],
        [
          "device_platform",
          "android"
        ],
        [
          "device_type",
          "PGT-AN10"
        ],
        [
          "os_version",
          "12"
        ],
        [
          "update_version_code",
          "74532"
        ]
      ],
      "headers": {
        "Accept": "application/json",
        "User-Agent": "com.phoenix.read/74532 (Linux; U; Android 12; zh_CN_#Hans; PGT-AN10; Build/V417IR;tt-ok/3.12.13.20)"
      },
      "body": "{\"biz_param\":{\"detail_page_version\":0,\"device_level\":1,\"disable_digg_stat\":false,\"disable_video_relate_book\":false,\"need_all_video_definition\":true,\"need_mp4_align\":false,\"use_os_player\":false,\"use_server_dns\":false,\"video_platform\":1024},\"mixed_video_id_map\":{\"1004\":[\"{episodeId}\"]},\"dr_scene\":\"player\"}",
      "gzip": false,
      "origin": "https://api5-normal-sinfonlinea.fqnovel.com",
      "medusaField21": 312,
      "medusaProfile": "device-v1"
    }
  ]
}
''';
    final stock = await HongguoSourcePolicy.load('test115','stock',()async=>old);
    expect(stock,isEmpty);
    final edited = jsonDecode(old) as Map;
    (edited['routes'] as List).removeLast();
    final custom = await HongguoSourcePolicy.load('test115','stock',()async=>jsonEncode(edited));
    expect(custom['routes'],hasLength(1));
  });
  final path =
      'source-extensions/guoapp-all-available-v1.2.0/hongguo-playback.json';
  Map<String, dynamic> policy() =>
      HongguoSourcePolicy.parse(File(path).readAsStringSync());
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'shipped source follows the working IPA tab-first with POST player fallback',
    () {
      final p = policy();
      final tab = p['routes'][0] as Map;
      final player = p['routes'][1] as Map;
      expect(p['schema'], 2);
      expect(p['routes'], hasLength(4));
      expect(tab['name'], 'video-tab');
      expect(tab['method'], 'GET');
      expect(tab['parser'], 'tab');
      expect(tab['medusaField21'], 312);
      expect(tab['medusaProfile'], 'device-v1');
      expect(player['name'], 'mobile-v5');
      expect(player['method'], 'POST');
      expect(player['parser'], 'mobile');
      expect(player['medusaField21'], 312);
      expect(player['medusaProfile'], 'device-v1');
      expect(player['gzip'], isFalse);
      expect(player['body'], contains('"{episodeId}"'));
      expect(tab['origin'], 'https://api5-normal-sinfonlinea.fqnovel.com');
      expect(player['origin'], tab['origin']);
      expect(tab['query'].firstWhere((q) => q[0] == 'version_code')[1], '74532');
      final preload = p['routes'][2] as Map;
      final backup = p['routes'][3] as Map;
      expect(preload['name'], 'preload');
      expect(preload['path'], '/novel/player/multi_video_model/preload/v1');
      expect(preload['method'], 'POST');
      expect(preload['gzip'], isTrue);
      expect(preload['parser'], 'mobile');
      expect(preload['origin'], 'https://reading.snssdk.com');
      expect(preload['body'], contains('dr_scene'));
      expect(backup['name'], 'mobile-backup');
      expect(backup['path'], '/novel/player/multi_video_model/v1/');
      expect(backup['origin'], 'https://api5-normal-sinfonlinec.fqnovel.com');
      expect(backup['gzip'], isTrue);
      expect(backup['body'], contains('video_id'));
      expect(jsonEncode(p), isNot(contains('device_id')));
    },
  );

  test(
    'source policy rejects identity override, unknown algorithms and external origins',
    () {
      for (final change in <void Function(Map<String, dynamic>)>[
        (p) => p['schema'] = 4,
        (p) => p['routes'][0]['signer'] = 'v6',
        (p) => p['routes'][0]['origin'] = 'https://other.invalid',
        (p) => p['routes'][0]['headers']['Cookie'] = 'secret',
        (p) => p['routes'][0]['query'].add(['device_id', 'override']),
        (p) => p['routes'][0]['body'] = 'GET body',
        (p) => p['routes'][0]['medusaField21'] = -1,
        (p) => p['routes'][0]['medusaField21'] = 65536,
        (p) => p['routes'][0]['medusaField21'] = 312.5,
        (p) => p['routes'][0]['medusaProfile'] = 'unknown-v2',
        (p) => p['routes'][0]['query'].add(['klink_egdi', 'static-token']),
      ]) {
        final p = policy();
        change(p);
        expect(
          () => HongguoSourcePolicy.parse(jsonEncode(p)),
          throwsFormatException,
        );
      }
    },
  );

  test('four named routes sync through schema 2 and remain bounded', () {
    final p = policy();
    final routes = p['routes'] as List;
    expect(routes, hasLength(4));
    expect(HongguoSourcePolicy.parse(jsonEncode(p)), p);
    routes.add({...routes.first as Map, 'name': 'unlisted'});
    expect(() => HongguoSourcePolicy.parse(jsonEncode(p)), throwsFormatException);
  });

  test('schema 3 requires all seven trusted upstreams and route provenance', () {
    final p = policy()..['schema'] = 3;
    p['upstreams'] = HongguoSourcePolicy.upstreamRepositories.entries.map((entry) => {
      'id': entry.key,
      'repository': entry.value,
      'revision': 'main-20261219',
      'mode': switch (entry.key) {
        'yangbin1322' => 'release-only',
        'xanerix' => 'private-module',
        'sfytj' => 'module-index',
        _ => 'source',
      },
    }).toList();
    for (final route in p['routes'] as List) {
      route['providers'] = ['n3urda', 'jackotom', 'zfdang'];
    }
    expect(HongguoSourcePolicy.parse(jsonEncode(p)), p);
    final missing = Map<String, dynamic>.from(p)..['upstreams'] = (p['upstreams'] as List).take(6).toList();
    expect(() => HongguoSourcePolicy.parse(jsonEncode(missing)), throwsFormatException);
    final badRoute = jsonDecode(jsonEncode(p)) as Map<String, dynamic>;
    badRoute['routes'][0]['providers'] = ['unknown'];
    expect(() => HongguoSourcePolicy.parse(jsonEncode(badRoute)), throwsFormatException);
    final wrongRepo = jsonDecode(jsonEncode(p)) as Map<String, dynamic>;
    wrongRepo['upstreams'][0]['repository'] = 'attacker/fake';
    expect(() => HongguoSourcePolicy.parse(jsonEncode(wrongRepo)), throwsFormatException);
  });

  test('only the exact obsolete shipped policy migrates to the repaired builtin, including cached fallback', () async {
    final old = File('source-extensions/guoapp-all-available-v1.1.6/hongguo-playback.json').readAsStringSync();
    expect(await HongguoSourcePolicy.load('migration-user', 'stable-source', () async => old), isEmpty);
    expect(await HongguoSourcePolicy.load('migration-user', 'stable-source', () async => '{broken'), isEmpty);
    final build102 = File('source-extensions/guoapp-all-available-v1.1.7/hongguo-playback.json').readAsStringSync();
    expect(await HongguoSourcePolicy.load('migration-user', 'stable-source', () async => build102), isEmpty);
    final shipped = policy();
    final oldV120 = Map<String, dynamic>.from(shipped)
      ..['routes'] = (shipped['routes'] as List).take(2).map((route) => Map<String, dynamic>.from(route as Map)).toList()
      ..['revision'] = 'hongguo-74732-20261203';
    for (final route in oldV120['routes'] as List) {
      route['method'] = 'GET';
      route['parser'] = 'tab';
      route['medusaField21'] = 369;
      route['medusaProfile'] = 'legacy';
      route['body'] = '';
      route['gzip'] = false;
      for (final pair in route['query'] as List) {
        if (pair[0] == 'version_code') pair[1] = '74732';
        if (pair[0] == 'version_name') pair[1] = '7.4.7.32';
      }
    }
    expect(await HongguoSourcePolicy.load('migration-user', 'stable-source', () async => jsonEncode(oldV120)), isEmpty);
    final custom = jsonDecode(old) as Map<String,dynamic>;
    custom['revision']='user-custom-policy';
    expect(await HongguoSourcePolicy.load('migration-user', 'stable-source', () async => jsonEncode(custom)),custom);
  });

  test(
    'last valid policy survives broken update, isolated by account and hidden space',
    () async {
      final p = policy();
      await HongguoSourcePolicy.load(
        'alice',
        'stable-source',
        () async => jsonEncode(p),
      );
      expect(
        await HongguoSourcePolicy.load(
          'alice',
          'stable-source',
          () async => '{broken',
        ),
        p,
      );
      for (final scope in ['bob', 'alice:private']) {
        await expectLater(
          HongguoSourcePolicy.load(
            scope,
            'stable-source',
            () async => '{broken',
          ),
          throwsFormatException,
        );
      }
      final next = policy()..['revision'] = 'source-only-update';
      expect(
        (await HongguoSourcePolicy.load(
          'alice',
          'stable-source',
          () async => jsonEncode(next),
        ))['revision'],
        'source-only-update',
      );
      expect(
        (await HongguoSourcePolicy.load(
          'alice',
          'stable-source',
          () async => throw const FormatException('offline'),
        ))['revision'],
        'source-only-update',
      );
    },
  );

  test(
    'source policy updates retain source URL, favorites and history identity',
    () {
      final api = Uri.https(sourcePackageHost, '/stable/hongguo.js');
      FilmSource source(Map config) => FilmSource.fromJson({
        'name': '红果',
        'api': '$api',
        'bundle': 'abc',
        'config': config,
      })!;
      final before = source({'baseUrl': 'https://hongguoduanju.com'});
      final after = source({
        'baseUrl': 'https://hongguoduanju.com',
        'playbackPolicy': 'hongguo-playback.json',
      });
      expect(after.url, before.url);
      expect(after.configFingerprint, isNot(before.configFingerprint));
    },
  );

  test(
    'open playback descriptor uses newly synchronized source, without reopening page',
    () async {
      final owner = await Prefs.currentScope();
      const stable = 'qiye-drama:0123456789abcdef01234567';
      FilmSource source(String revision) => FilmSource.fromJson({
        'name': '红果',
        'api': 'https://$sourcePackageHost/stable/hongguo.js',
        'bundle': 'abc',
        'webId': stable,
        'config': {
          'baseUrl': 'https://hongguoduanju.com',
          'playbackPolicy': policy()..['revision'] = revision,
        },
      })!;
      final openPage = source('old-source');
      final updated = source('new-source');
      final bank = SourceBank(owner);
      await bank.saveServerCatalog([
        SourceRule.fromJson({
          'bookSourceName': '红果',
          'bookSourceUrl': stable,
          'channelScope': 'drama',
          'accountSource': true,
          'videoSource': updated.toJson(),
        }),
      ], 'server-revision-2');
      final backend = FilmBackend();
      addTearDown(backend.close);
      expect(
        (await backend.hongguoPlaybackPolicy(openPage))['revision'],
        'new-source',
      );
    },
  );

  test(
    'native binding carries the immutable source recipe and foreground mode',
    () async {
      const channel = MethodChannel('dev.openhongguo/flutter');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final p = policy();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createClient') return '{"id":42}';
        final raw = call.arguments as Map;
        expect(raw['method'], 'resolvePlayback');
        expect(jsonDecode(raw['args'] as String), ['123', false, p]);
        return '{"error":{"code":"ANONYMOUS_LIMITED","message":"empty"}}';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = await sdk.OpenhongguoClient.create();
      await expectLater(
        client.resolvePlayback('123', policy: p),
        throwsA(isA<sdk.OpenhongguoException>()),
      );
    },
  );
}
