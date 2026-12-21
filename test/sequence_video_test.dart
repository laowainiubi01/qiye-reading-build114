import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:qread_plus/models.dart';
import 'package:qread_plus/danmaku.dart';
import 'package:qread_plus/native_video.dart';
import 'package:qread_plus/sequence_video.dart';
import 'package:qread_plus/video_scrub_bar.dart';
import 'package:qread_plus/hongguo_playback.dart';
import 'package:qread_plus/hongguo_switch.dart';
import 'package:video_player/video_player.dart' as player_api;

class FakeVideo extends VideoPlayerPlatform {
  final Duration total,loaded;
  final Size size;
  int failInitializations;
  FakeVideo({this.total=const Duration(seconds:10),this.loaded=const Duration(seconds:10),
    this.size=const Size(1920,1080),this.failInitializations=0});
  final streams = <int, StreamController<VideoEvent>>{};
  final urls = <String?>[], played = <int>[];
  final formats = <VideoFormat?>[];
  final headers=<Map<String,String>>[], actions=<String>[];
  final disposed=<int>[];
  final positions = <int, Duration>{};
  final speeds=<int,double>{};
  final viewTypes = <VideoViewType>[];
  @override Future<int?> createWithOptions(VideoCreationOptions options) {
    viewTypes.add(options.viewType);
    return create(options.dataSource);
  }
  @override Future<void> init() async {actions.add('init');}
  @override Future<int?> create(DataSource source) async {
    final id = urls.length; urls.add(source.uri);headers.add(Map<String,String>.of(source.httpHeaders));actions.add('create:$id');
    formats.add(source.formatHint);
    final failInitialization = failInitializations > 0;
    if (failInitialization) failInitializations--;
    late final StreamController<VideoEvent> stream;
    // Native EventChannel event streams are broadcast streams. Deliver startup
    // events after subscription so disposal has the same cancellation contract.
    stream=StreamController<VideoEvent>.broadcast(onListen:(){
      actions.add('listen:$id');
      if (failInitialization) {
        stream.addError(PlatformException(code:'VideoError',message:'network connection failed'));
        return;
      }
      stream.add(VideoEvent(eventType:VideoEventType.initialized,
        size:size,duration:total));
      stream.add(VideoEvent(eventType:VideoEventType.bufferingUpdate,
        buffered:[DurationRange(Duration.zero,loaded)]));
    },onCancel:(){actions.add('cancel:$id');});
    streams[id]=stream;
    return id;
  }
  @override Stream<VideoEvent> videoEventsFor(int id) => streams[id]!.stream;
  @override Future<void> dispose(int id) async {disposed.add(id);actions.add('dispose:$id');}
  @override Future<void> play(int id) async { played.add(id); }
  @override Future<void> pause(int id) async {actions.add('pause:$id');}
  @override Future<void> setLooping(int id, bool value) async {}
  @override Future<void> setVolume(int id, double value) async {}
  @override Future<void> setMixWithOthers(bool value)async {}
  @override Future<void> setPlaybackSpeed(int id, double value) async {speeds[id]=value;}
  @override Future<Duration> getPosition(int id) async => positions[id] ?? Duration.zero;
  @override Future<void> seekTo(int id, Duration position) async {
    actions.add('seek:$id:${position.inMilliseconds}');
    positions[id] = position;
  }
  @override Widget buildView(int id) => Texture(textureId: id);
}

// Stream cancellation can complete outside the fake timer zone. Drive those
// platform-style futures before asserting native decoder disposal or advancing
// the recovery timeout; fake time alone does not flush them.
Future<void> flushPlatformFutures(WidgetTester tester) async {
  for(var i=0;i<3;i++){
    await tester.pump();
    await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:1)));
  }
  await tester.pump();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for(final intro in [0,2]) {
  testWidgets('local Hongguo preloads and chains with $intro second intro on one native player', (tester) async {
    SharedPreferences.setMockInitialValues({
      'qread.sequence.skip.v1.intro-queue-test.intro':intro,
      'qread.sequence.skip.v1.intro-queue-test.outro':3,
    });
    final root = Directory.systemTemp.createTempSync('qiye-hongguo-queue-test-');
    addTearDown(() {if(root.existsSync())root.deleteSync(recursive:true);});
    final fake = FakeVideo(total:const Duration(minutes:3),loaded:const Duration(minutes:3));
    VideoPlayerPlatform.instance = fake;
    final requests = <(String,bool)>[], enqueued = <Map>[];
    final files = <String,File>{};
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      if(call.method=='snapshot')return {'queueSupported':true,'queueStartSupported':true};
      if(call.method=='enqueueNext')enqueued.add(call.arguments as Map);
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(NativeVideoBridge.channel,null));
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'红果完整预载',episodes:const ['第一集','第二集','第三集'],initialIndex:0,
      settingsKey:'intro-queue-test',
      nativeBridge:NativeVideoBridge(enabled:true),
      resolve:(i)async=>HongguoEpisodeLink(Uri.https('hongguoduanju.com','/player/123/${i+1}')),
      hongguoMediaPreparer:(link,cancelled,{required background})async{
        final id=link.uri.pathSegments.last;requests.add((id,background));
        final dir=Directory('${root.path}/$id')..createSync();
        final file=File('${dir.path}/episode.mp4')..writeAsStringSync('prepared-$id');
        files[id]=file;
        return MediaLink(file.uri,const {},format:MediaStreamFormat.mp4);
      },
    )));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(seconds:1));
    await flushPlatformFutures(tester);
    expect(requests,[('1',false),('2',true)]);
    expect(enqueued,hasLength(1));
    expect(Uri.parse(enqueued.single['uri'] as String).scheme,'file');
    expect(enqueued.single['startPositionMs'],intro*1000);
    expect(enqueued.single['outroSkipMs'],3000);
    // Three minutes remain: the old <=45s gate would not prepare this item.
    expect(fake.positions[0]??Duration.zero,Duration(seconds:intro));
    expect(files['1']!.existsSync(),isTrue);
    expect(files['2']!.existsSync(),isTrue);
    final token=enqueued.single['token'] as int;
    await messenger.handlePlatformMessage(NativeVideoBridge.queueChannel.name,
      NativeVideoBridge.queueChannel.codec.encodeMethodCall(MethodCall('queueEvent',{
        'type':'changed','playerId':0,'token':token,'durationMs':180000,'positionMs':intro*1000,
        'previousPositionMs':180000,'width':720,'height':1280,'bufferedMs':[[0,180000]],
      })),(_){});
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(seconds:1));
    await flushPlatformFutures(tester);
    expect(requests,[('1',false),('2',true),('3',true)]);
    expect(enqueued,hasLength(2));
    expect(enqueued.last['startPositionMs'],intro*1000);
    expect(fake.actions.where((a)=>a.startsWith('seek:')).length,intro==0?0:1);
    expect(fake.urls,hasLength(1));
    expect(files['1']!.existsSync(),isFalse);
    expect(files['2']!.existsSync(),isTrue);
    expect(files['3']!.existsSync(),isTrue);
    final dynamic pageState=tester.state(find.byType(SequenceVideoPage));
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
    // Alternate real I/O and fake-zone microtasks: awaiting a fake-zone disposal
    // directly inside runAsync can deadlock when filesystem cleanup is slow.
    final disposal=pageState.nativePlayerDisposal as Future<void>?;
    var disposalFinished=disposal==null;
    if(disposal!=null)unawaited(disposal.then((_)=>disposalFinished=true));
    for(var attempt=0;attempt<250&&!disposalFinished;attempt++){
      await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:20)));
      await tester.pump(const Duration(milliseconds:20));
    }
    expect(disposalFinished,isTrue,reason:'native ownership cleanup did not finish');
    expect(files['2']!.existsSync(),isFalse);
    expect(files['3']!.existsSync(),isFalse);
    expect(fake.disposed,[0]);
  });
  }

  testWidgets('intro and outro skips use native handoff and changing skip settings replaces queued start', (tester) async {
    SharedPreferences.setMockInitialValues({
      'qread.sequence.skip.v1.native-skip-test.intro':2,
      'qread.sequence.skip.v1.native-skip-test.outro':3,
    });
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final enqueued=<Map>[],cancelled=<int>[];
    var now=DateTime(2026,11,23);
    final messenger=tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel,(call)async{
      final args=call.arguments as Map;
      switch(call.method){
        case 'snapshot':return {'queueSupported':true,'queueStartSupported':true};
        case 'enqueueNext':enqueued.add(args);return true;
        case 'cancelNext':cancelled.add(args['token'] as int);return true;
        case 'advanceNext':
          fake.positions[0]=const Duration(seconds:2);
          return {'type':'changed','playerId':0,'token':args['token'],'durationMs':10000,
            'positionMs':2000,'previousPositionMs':7000,'width':720,'height':1280,'bufferedMs':[[0,10000]]};
        default:return true;
      }
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(NativeVideoBridge.channel,null));
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'跳过片头片尾接播',settingsKey:'native-skip-test',
      episodes:const ['一','二','三'],initialIndex:0,now:()=>now,
      nativeBridge:NativeVideoBridge(enabled:true),
      resolve:(i)async=>MediaLink(Uri.https('video.test','/$i.mp4'),const {}),
    )));
    await flushPlatformFutures(tester);await tester.pump(const Duration(seconds:1));
    await flushPlatformFutures(tester);
    expect(enqueued,hasLength(1));expect(enqueued.single['startPositionMs'],2000);
    expect(enqueued.single['outroSkipMs'],3000);
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    final player=state.current as player_api.VideoPlayerController;
    fake.positions[0]=const Duration(seconds:7);
    await tester.pump(const Duration(seconds:1));await flushPlatformFutures(tester);
    expect(state.index,1);expect(state.current,same(player));
    expect(player.value.position,const Duration(seconds:2));
    expect(player.value.duration,const Duration(seconds:10));
    expect(state.lastHandoff,'native-queue');expect(fake.urls,hasLength(1));
    await tester.pump(const Duration(seconds:1));await flushPlatformFutures(tester);
    expect(enqueued,hasLength(2));final oldToken=enqueued.last['token'];
    state.introSeconds=4;state.maybeStartPrefetch();await flushPlatformFutures(tester);
    expect(cancelled,contains(oldToken));
    now=now.add(const Duration(seconds:9));
    await tester.pump(const Duration(seconds:1));await flushPlatformFutures(tester);
    expect(enqueued,hasLength(3));expect(enqueued.last['startPositionMs'],4000);
    expect(fake.urls,hasLength(1));
    await tester.pumpWidget(const SizedBox());await flushPlatformFutures(tester);
  });

  testWidgets('rejected native next item releases its file and bounds background retries', (tester) async {
    final root=Directory.systemTemp.createTempSync('qiye-hongguo-rejected-test-');
    addTearDown(() {if(root.existsSync())root.deleteSync(recursive:true);});
    final fake=FakeVideo(total:const Duration(minutes:3),loaded:const Duration(minutes:3));
    VideoPlayerPlatform.instance=fake;
    final files=<String,File>{};
    var attempts=0, now=DateTime(2026,11,23);
    final messenger=tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel,(call)async{
      if(call.method=='snapshot')return {'queueSupported':true};
      if(call.method=='enqueueNext')attempts++;
      return call.method!='enqueueNext';
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(NativeVideoBridge.channel,null));
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'红果队列拒绝',episodes:const ['一','二'],initialIndex:0,
      now:()=>now,
      nativeBridge:NativeVideoBridge(enabled:true),
      resolve:(i)async=>HongguoEpisodeLink(Uri.https('hongguoduanju.com','/player/123/${i+1}')),
      hongguoMediaPreparer:(link,cancelled,{required background})async{
        final id=link.uri.pathSegments.last;
        final dir=Directory('${root.path}/$id')..createSync();
        final file=File('${dir.path}/episode.mp4')..writeAsStringSync(id);files[id]=file;
        return MediaLink(file.uri,const {},format:MediaStreamFormat.mp4);
      },
    )));
    await flushPlatformFutures(tester);await tester.pump(const Duration(seconds:1));
    await flushPlatformFutures(tester);
    expect(files['1']!.existsSync(),isTrue);
    expect(files['2']!.existsSync(),isFalse);
    expect(fake.disposed,isEmpty);
    for(var i=0;i<4;i++){
      now=now.add(const Duration(seconds:9));
      await tester.pump(const Duration(seconds:1));
      await flushPlatformFutures(tester);
    }
    expect(attempts,3);
    expect(files['1']!.existsSync(),isTrue);
    expect(files['2']!.existsSync(),isFalse);
    await tester.pumpWidget(const SizedBox());await flushPlatformFutures(tester);
    expect(files['1']!.existsSync(),isFalse);
  });

  testWidgets('leaving during Hongguo prefetch discards its late file and never enqueues it', (tester) async {
    final root=Directory.systemTemp.createTempSync('qiye-hongguo-cancel-test-');
    addTearDown(() {if(root.existsSync())root.deleteSync(recursive:true);});
    final fake=FakeVideo(total:const Duration(minutes:3),loaded:const Duration(minutes:3));
    VideoPlayerPlatform.instance=fake;
    final lateMedia=Completer<MediaLink>();
    final enqueued=<Object?>[];var backgroundStarted=false;
    final messenger=tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel,(call)async{
      if(call.method=='snapshot')return {'queueSupported':true};
      if(call.method=='enqueueNext')enqueued.add(call.arguments);
      return true;
    });
    addTearDown(()=>messenger.setMockMethodCallHandler(NativeVideoBridge.channel,null));
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'红果取消预载',episodes:const ['一','二'],initialIndex:0,
      nativeBridge:NativeVideoBridge(enabled:true),
      resolve:(i)async=>HongguoEpisodeLink(Uri.https('hongguoduanju.com','/player/123/${i+1}')),
      hongguoMediaPreparer:(link,cancelled,{required background})async{
        if(background){backgroundStarted=true;return lateMedia.future;}
        final dir=Directory('${root.path}/current')..createSync();
        return MediaLink((File('${dir.path}/episode.mp4')..writeAsStringSync('current')).uri,const {},format:MediaStreamFormat.mp4);
      },
    )));
    await flushPlatformFutures(tester);await tester.pump(const Duration(seconds:1));
    await flushPlatformFutures(tester);expect(backgroundStarted,isTrue);
    await tester.pumpWidget(const SizedBox());await flushPlatformFutures(tester);
    final dir=Directory('${root.path}/late')..createSync();
    final lateFile=File('${dir.path}/episode.mp4')..writeAsStringSync('late');
    lateMedia.complete(MediaLink(lateFile.uri,const {},format:MediaStreamFormat.mp4));
    await flushPlatformFutures(tester);
    expect(lateFile.existsSync(),isFalse);expect(enqueued,isEmpty);
  });

  const emptyEvidence = <String, Object?>{
    'localEmptyCooldown': true, 'retryAfterMs': 5000,
    'coolingDown': false, 'speculative': false,
    'attempts': [
      {'route':'mobile-v5','httpStatus':200,'responseBytes':0,'elapsedMs':65,'outcome':'empty'},
      {'route':'video-tab','httpStatus':200,'responseBytes':0,'elapsedMs':172,'outcome':'empty'},
      {'route':'mobile-v5','httpStatus':200,'responseBytes':0,'elapsedMs':66,'outcome':'empty'},
      {'route':'video-tab','httpStatus':200,'responseBytes':0,'elapsedMs':75,'outcome':'empty'},
    ],
  };
  final pageUri = Uri.https('hongguoduanju.com','/player/1234/5678');
  final emptyFailure = HongguoPlaybackFailure(pageUri, 'hongguo-model-anonymous_limited',
      '红果内置线路暂未返回视频', diagnostics: emptyEvidence);
  final inheritedFailure = HongguoPlaybackFailure(pageUri, 'hongguo-model-anonymous_limited',
      'cached', diagnostics: {...emptyEvidence,'localEmptyCooldown':false,
        'cachedLocalEmpty':true,'coolingDown':true,'retryAfterMs':2007});
  for (final mode in ['ready','pending','exit','failed','changed']) {
    testWidgets('第六集继承冷却时备用、剩余时间和取消 $mode', (tester) async {
      final fake = FakeVideo();
      VideoPlayerPlatform.instance = fake;
      var attempts = 0, backups = 0, refreshes = 0;
      HongguoEpisodeLink episode() => HongguoEpisodeLink(pageUri,
        standbyRevision:'b'*64, standby:(cancelled) async {
          backups++;
          if (mode == 'failed') throw const FormatException('暂无备用');
          return MediaLink(Uri.parse('https://example.test/standby-6.mp4'), const {});
        });
      await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
        title:'切集', episodes:List.generate(6,(i)=>'第${i+1}集'), initialIndex:5,
        nativeBridge:NativeVideoBridge(enabled:false), qualityLoader:(_)async=>[],
        resolve:(i) async => i!=5 ? MediaLink(Uri.parse('https://example.test/5.mp4'),const {}) :
            mode=='ready'||mode=='failed' ? episode() : HongguoEpisodeLink(pageUri),
        refresh:(i) async {expect(i,5);refreshes++;return episode();},
        hongguoMediaPreparer:(link,cancelled,{required background})async{
          attempts++;
          if(attempts==1) throw inheritedFailure;
          if(mode=='failed') return MediaLink(Uri.parse('https://example.test/6.mp4'),const {});
          throw emptyFailure;
        },
      )));
      await flushPlatformFutures(tester);
      await tester.pump(const Duration(milliseconds:100));
      final dynamic state = tester.state(find.byType(SequenceVideoPage));
      expect(find.text('重试'),findsNothing);
      expect(attempts,1);
      expect(backups,mode=='ready'||mode=='failed'?1:0);
      if(mode=='ready'){
        expect(state.error,isNull);
        expect(state.playbackSnapshot()['hongguoStandby']['status'],'resolved');
        expect(fake.urls.single,endsWith('standby-6.mp4'));
      }else{
        expect(find.text('正在加载第 6 集'),findsOneWidget);
        expect(state.playbackSnapshot()['emptyResponseRetry']['targetEpisode'],6);
      }
      if(mode=='exit') await tester.pumpWidget(const SizedBox());
      if(mode=='changed') {unawaited(state.open(4) as Future<void>);await flushPlatformFutures(tester);}
      await tester.pump(const Duration(milliseconds:1850));
      expect(refreshes,0);
      await tester.pump(const Duration(milliseconds:160));
      await flushPlatformFutures(tester);
      final retry = mode=='pending'||mode=='failed';
      expect(refreshes,retry?1:0);
      expect(backups,retry||mode=='ready'?1:0);
      if(mode!='exit') expect(state.error,isNull);
      if(mode=='changed') expect(state.index,4);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('第八集主线路空响应后用同集备用文件续播，成功后不触发二次重试', (tester) async {
    final fake=FakeVideo();
    VideoPlayerPlatform.instance=fake;
    final dir = Directory.systemTemp.createTempSync('qiye-hongguo-standby-test-');
    addTearDown(() { if (dir.existsSync()) dir.deleteSync(recursive:true); });
    final episodeFile = File('${dir.path}/episode.mp4');
    final plan=HongguoSwitchPlan.parse('1234',
        jsonEncode({'seriesId':'1234','index':8,'videoId':'5678'}),pageUri)!;
    plan.revision='a'*64;
    var transfers=0, refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'第八集',episodes:List.generate(8,(i)=>'第${i+1}集'),initialIndex:7,
      initialPosition:const Duration(seconds:3),
      nativeBridge:NativeVideoBridge(enabled:false),qualityLoader:(_)async=>[],
      resolve:(i)async=>HongguoEpisodeLink(pageUri,plan:plan,standby:(_)async=>
        HongguoStandbyFile(pageUri,(stop,stage,bytes)async{
          transfers++;
          stage(true);bytes(100);stage(false);
          // Keep the fake player local. A real danmaku endpoint here would
          // start a native SDK future shared with unrelated layout tests.
          episodeFile.writeAsStringSync('episode 8');
          return MediaLink(episodeFile.uri,const {},format:MediaStreamFormat.mp4);
        })),
      refresh:(_)async{refreshes++;throw StateError('unexpected');},
      hongguoMediaPreparer:(link,cancelled,{required background})async=>throw emptyFailure,
    )));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(milliseconds:200));
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(state.error,isNull);
    expect(state.current.value.isInitialized,isTrue);
    expect(state.playbackSnapshot()['hongguoStandby']['status'],'resolved');
    expect(state.playbackSnapshot()['hongguoStandby']['stage'],'resolved');
    expect(fake.actions,contains('seek:0:3000'));
    await tester.pump(const Duration(seconds:6));
    expect(transfers,1);expect(refreshes,0);
    expect(episodeFile.existsSync(), isTrue);
    expect(fake.urls.single, episodeFile.uri.toString());
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
    expect(episodeFile.existsSync(), isFalse);
  });

  testWidgets('四个 HTTP 200 空响应转到已授权同一集，保留续播位置', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    var attempts=0, backups=0;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '同集备用', episodes: const ['第1集'], initialIndex: 0,
      initialPosition: const Duration(seconds:3),
      nativeBridge: NativeVideoBridge(enabled:false), qualityLoader: (_) async => [],
      resolve: (_) async => HongguoEpisodeLink(pageUri,
        standbyRevision: 'a'*64, standby: (cancelled) async {
          expect(cancelled(),isFalse);
          backups++;
          return MediaLink(Uri.parse('https://example.test/standby.mp4'), const {});
        }),
      hongguoMediaPreparer: (link,cancelled,{required background}) async {
        attempts++;
        throw emptyFailure;
      },
    )));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(milliseconds:200));
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    expect(state.error,isNull);
    expect(state.current.value.isInitialized,isTrue);
    expect(state.playbackSnapshot()['hongguoStandby']['status'],'resolved');
    expect(state.playbackSnapshot()['hongguoStandby']['revision'],'a'*12);
    expect(attempts,1);
    expect(backups,1);
    expect(fake.actions,contains('seek:0:3000'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  for (final leave in [false,true]) {
    testWidgets('空响应冷却后最多自动刷新一次，退出取消 $leave', (tester) async {
      VideoPlayerPlatform.instance = FakeVideo();
      var refreshes=0, attempts=0;
      await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
        title:'空响应自动恢复', episodes:const ['第1集'], initialIndex:0,
        nativeBridge: NativeVideoBridge(enabled:false), qualityLoader: (_) async => [],
        resolve: (_) async => HongguoEpisodeLink(pageUri),
        refresh: (_) async {
          refreshes++;
          return HongguoEpisodeLink(pageUri);
        },
        hongguoMediaPreparer: (link,cancelled,{required background}) async {
          attempts++;
          throw emptyFailure;
        },
      )));
      await flushPlatformFutures(tester);
      await tester.pump(const Duration(milliseconds:4900));
      expect(refreshes,0);
      expect(attempts,1);
      if(leave) await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds:200));
      await flushPlatformFutures(tester);
      await tester.pump(const Duration(seconds:7));
      expect(refreshes,leave ? 0 : 1);
      expect(attempts,leave ? 1 : 2);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets('本地冷却时才同步成功的备用包在自动重试时可以使用', (tester) async {
    VideoPlayerPlatform.instance = FakeVideo();
    var calls=0;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title:'后台同步', episodes:const ['第1集'], initialIndex:0,
      nativeBridge: NativeVideoBridge(enabled:false), qualityLoader: (_) async => [],
      resolve: (_) async => HongguoEpisodeLink(pageUri),
      refresh: (_) async => HongguoEpisodeLink(pageUri, standbyRevision: 'a'*64,
          standby: (_) async {
            calls++;
            return MediaLink(Uri.parse('https://example.test/new.mp4'),const {});
          }),
      hongguoMediaPreparer: (link,cancelled,{required background}) async => throw emptyFailure,
    )));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(milliseconds:5100));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(milliseconds:200));
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    expect(calls,1);
    expect(state.playbackSnapshot()['hongguoStandby']['status'],'resolved');
    expect(state.current.value.isInitialized,isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('红果失败重试刷新分集并保留失败诊断和续播位置', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    var resolves = 0, refreshes = 0;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '红果续播恢复', episodes: const ['第162集'], initialIndex: 0,
      initialPosition: const Duration(seconds: 3),
      nativeBridge: NativeVideoBridge(enabled: false), qualityLoader: (_) async => [],
      resolve: (_) async {
        resolves++;
        throw HongguoPlaybackFailure(Uri.parse('https://www.hongguoduanju.com/player/123/456'),
          'hongguo-model-anonymous_limited', '红果播放接口返回空响应', diagnostics: const {
            'attempts': [{'route': 'mobile-v5', 'httpStatus': 200, 'responseBytes': 0, 'outcome': 'empty'}],
          });
      },
      refresh: (_) async {
        refreshes++;
        return MediaLink(Uri.parse('https://example.test/recovered.mp4'), const {});
      },
    )));
    await tester.pump(const Duration(milliseconds: 100));
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    expect(state.error, isNotNull);
    expect(state.playbackSnapshot()['lastOpenFailure']['resumeMs'], 3000);
    await tester.tap(find.text('重试'));
    await flushPlatformFutures(tester);
    await tester.pump(const Duration(milliseconds: 200));
    expect(resolves, 1);
    expect(refreshes, 1);
    expect(state.error, isNull);
    expect(state.current.value.isInitialized, isTrue);
    expect(fake.actions, contains('seek:0:3000'));
    final Map<String, Object?> report = state.playbackSnapshot();
    expect(report.containsKey('openFailure'), isFalse);
    expect((report['lastOpenFailure'] as Map)['code'], 'hongguo-model-anonymous_limited');
    expect((report['recentOpenFailures'] as List).length, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('首条 HLS 线路初始化失败后自动尝试备用 CDN', (tester) async {
    final fake = FakeVideo(failInitializations: 2);
    VideoPlayerPlatform.instance = fake;
    var refreshes = 0;
    await tester.pumpWidget(MaterialApp(
      home: SequenceVideoPage(
        title: '51吃瓜 CDN 回退',
        episodes: const ['正片'],
        initialIndex: 0,
        enableDeviceCache: false,
        nativeBridge: NativeVideoBridge(enabled: false),
        qualityLoader: (_) async => [],
        initialFallbackRetries: 1,
        resolve: (_) async => MediaLink(
          Uri.parse('https://cdn-a.sxtmo.com/video/master.m3u8'),
          const {'Referer': 'https://51chigua7m.cc/'},
          format: MediaStreamFormat.hls,
        ),
        refresh: (_) async {
          refreshes++;
          return MediaLink(
            Uri.parse('https://cdn-b.sxtmo.com/video/master.m3u8'),
            const {'Referer': 'https://51chigua7m.cc/'},
            format: MediaStreamFormat.hls,
          );
        },
      ),
    ));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    expect(refreshes, 1);
    expect(fake.urls.take(2), everyElement('https://cdn-a.sxtmo.com/video/master.m3u8'));
    expect(fake.urls.last, 'https://cdn-b.sxtmo.com/video/master.m3u8');
    expect(fake.formats.last, VideoFormat.hls);
    expect(state.error, isNull);
    expect(state.current.value.isInitialized, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await flushPlatformFutures(tester);
  });

  testWidgets('退出播放器时先保存当前位置，再返回作品详情', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Scaffold()));
    final recorded = <Duration>[];
    final returned = navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => SequenceVideoPage(
      title: '退出测试', episodes: const ['第一集'], initialIndex: 0,
      nativeBridge: NativeVideoBridge(enabled: false),
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/exit.mp4'), const {}),
      onProgress: (_, position, __) => recorded.add(position),
    ))).then((_) => recorded.lastOrNull);
    await flushPlatformFutures(tester);
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    final controller = state.current as player_api.VideoPlayerController;
    const latest = Duration(seconds: 7);
    controller.value = controller.value.copyWith(position: latest);
    recorded.clear();
    navigator.currentState!.pop();
    await tester.pump();
    expect(await returned, latest);
    await tester.pumpAndSettle();
    await flushPlatformFutures(tester);
    expect(recorded, [latest]);
  });

  testWidgets('原生画面使用完整视口，即使初始化时没有尺寸', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fake = FakeVideo(size: Size.zero);
    VideoPlayerPlatform.instance = fake;
    final address = Completer<MediaLink>();
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '竖版尺寸', episodes: const ['第一集'], initialIndex: 0,
      nativeBridge: NativeVideoBridge(enabled: false),
      qualityLoader: (_) async => [], resolve: (_) => address.future,
    )));
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    state.useNativeSurface = true;
    address.complete(MediaLink(Uri.parse('https://video.test/vertical.m3u8'), const {}));
    await flushPlatformFutures(tester);
    expect(fake.viewTypes, [VideoViewType.platformView]);
    expect(tester.getSize(find.byType(Texture)), const Size(390, 844));
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
  });

  testWidgets('短剧裁切竖版有效画面并将弹幕移到画面上方', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    VideoPlayerPlatform.instance = FakeVideo();
    final danmakuEpisode = Uri.https('hongguoduanju.com', '/player/1234/5678');
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '短剧布局', episodes: const ['第一集'], initialIndex: 0, shortDrama: true,
      nativeBridge: NativeVideoBridge(enabled: false),
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/padded.m3u8'), const {},
        danmakuEpisode: danmakuEpisode, portraitContentRatio: 9 / 16),
    )));
    await flushPlatformFutures(tester);
    await tester.tap(find.byKey(const ValueKey('video-tap-surface')));
    await tester.pump();
    final toggle = find.byKey(const ValueKey('danmaku-switch'));
    expect(toggle, findsNothing);
    expect(find.text('画质 · 自动'), findsNothing);
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    final feed = state.danmaku as DanmakuFeed;
    final crop = find.descendant(
      of: find.byKey(ObjectKey(state.current)), matching: find.byType(ClipRect),
    ).first;
    expect(tester.getSize(crop).width, 390);
    expect(tester.getSize(crop).aspectRatio, closeTo(9 / 16, .001));
    expect(tester.getSize(find.byType(Texture)).aspectRatio, closeTo(16 / 9, .001));
    feed.configure(active: false, enabled: false);
    feed.items = const [(timeMs: 10, text: '一条弹幕')];
    feed.configure(active: false, enabled: true);
    await tester.pump();
    expect(toggle, findsOneWidget);
    final comments = tester.widget<DanmakuLayer>(find.byType(DanmakuLayer));
    expect(comments.aboveVideo, isTrue);
    expect(tester.getRect(find.byType(DanmakuLayer)).bottom, lessThan(tester.getRect(crop).top));
    await tester.tap(toggle);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final disable = find.widgetWithText(CheckedPopupMenuItem<bool>, '关闭弹幕');
    expect(disable, findsOneWidget);
    await tester.tap(disable);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DanmakuLayer), findsNothing);
    expect(find.byTooltip('弹幕设置'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(tester.widget<CheckedPopupMenuItem<bool>>(disable).checked, isTrue);
    await tester.tap(find.text('开启弹幕'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DanmakuLayer), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
  });

  testWidgets('竖屏横版视频在原有黑边显示弹幕，旋转后恢复画内弹幕', (tester) async {
    tester.view.physicalSize = const Size(426, 922);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    VideoPlayerPlatform.instance = FakeVideo();
    final episode = Uri.https('hongguoduanju.com', '/player/1234/5678');
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '竖屏横版短剧', episodes: const ['第一集'], initialIndex: 0,
      shortDrama: true, nativeBridge: NativeVideoBridge(enabled: false),
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/wide.m3u8'),
        const {}, danmakuEpisode: episode),
    )));
    await flushPlatformFutures(tester);
    final picture = find.byType(Texture);
    final original = tester.getRect(picture);
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    final feed = state.danmaku as DanmakuFeed;
    feed.configure(active: false, enabled: false);
    feed.items = const [(timeMs: 10, text: '黑边弹幕')];
    feed.configure(active: false, enabled: true);
    await tester.pump();
    final layer = find.byType(DanmakuLayer);
    expect(tester.widget<DanmakuLayer>(layer).aboveVideo, isTrue);
    expect(tester.getRect(layer).bottom, lessThanOrEqualTo(original.top - 6));
    expect(tester.getRect(picture), original);

    tester.view.physicalSize = const Size(922, 426);
    await tester.pump();
    expect(tester.widget<DanmakuLayer>(layer).aboveVideo, isFalse);
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
  });

  testWidgets('上一次拖动尚未完成时可再次拖动，旧请求完成不会覆盖滑块', (tester) async {
    final seeks = <Duration, Completer<void>>{};
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: VideoScrubBar(
      duration: const Duration(seconds: 100), position: Duration.zero,
      buffered: const Duration(seconds: 2), enabled: true,
      onStart: () {}, onCancel: () {}, preview: (_) async => null,
      onSeek: (position) => seeks.putIfAbsent(position, Completer<void>.new).future,
    )))));
    Slider slider() => tester.widget<Slider>(find.byType(Slider));
    slider().onChangeStart!(10000);
    slider().onChangeEnd!(10000);
    await tester.pump();
    expect(slider().onChanged, isNotNull);
    slider().onChangeStart!(60000);
    slider().onChangeEnd!(60000);
    await tester.pump();
    expect(seeks.length, 2);
    seeks[const Duration(seconds: 10)]!.complete();
    await tester.pump();
    expect(slider().value, 60000);
    expect(slider().onChanged, isNotNull);
    seeks[const Duration(seconds: 60)]!.complete();
    await tester.pump();
  });

  testWidgets('短剧首次播放只配置一次播放器，首帧等待在播放进度前保留', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      calls.add(call.method);
      if (call.method == 'snapshot') return <String, dynamic>{};
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeVideoBridge.channel, null));
    final address = Completer<MediaLink>();
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '冷启动测试', episodes: const ['第一集'], initialIndex: 0, fastStartup: true,
      nativeBridge: NativeVideoBridge(enabled: true), qualityLoader: (_) async => [],
      resolve: (_) => address.future,
    )));
    expect(find.text('正在提取播放链接'), findsOneWidget);
    final loadingCard = find.byKey(const ValueKey('video-load-status'));
    final initialBounds = tester.getRect(loadingCard);
    expect(initialBounds.width, lessThanOrEqualTo(240));
    expect(initialBounds.left, lessThan(40));
    expect(initialBounds.top, lessThan(100));
    expect(initialBounds.contains(tester.getCenter(find.byType(Scaffold))), isFalse);
    // The status must not consume taps intended to reveal the player controls.
    await tester.tapAt(tester.getCenter(loadingCard));
    await tester.pump();
    expect(find.byTooltip('返回'), findsOneWidget);
    expect(tester.getRect(loadingCard).top, greaterThanOrEqualTo(60));
    expect(fake.urls, isEmpty);
    address.complete(MediaLink(Uri.parse('https://video.test/first.mp4'), const {}));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(calls.where((call) => call == 'configure'), hasLength(1));
    expect(calls.where((call) => call == 'startPrepared'), hasLength(1));
    expect(fake.played, [0]);
    expect(find.text('正在等待视频首帧'), findsOneWidget);
    fake.positions[0] = const Duration(milliseconds: 700);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-load-stage')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('过期的播放请求先更新，扩展名缺失时仍传递 HLS 和请求头', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    final now = DateTime.utc(2026);
    var refreshed = 0;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '播放协议', episodes: const ['第一集'], initialIndex: 0, now: () => now,
      qualityLoader: (_) async => [],
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/old'), const {},
        expiresAt: now.subtract(const Duration(seconds: 1))),
      refresh: (_) async {
        refreshed++;
        return MediaLink(Uri.parse('https://video.test/current'), const {'Referer': 'https://source.test/'},
          format: MediaStreamFormat.hls, expiresAt: now.add(const Duration(hours: 1)));
      },
    )));
    await tester.pump();
    expect(refreshed, 1);
    expect(fake.urls, ['https://video.test/current']);
    expect(fake.formats, [VideoFormat.hls]);
    expect(fake.headers.single['Referer'], 'https://source.test/');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('原生时钟前进但画面卡住时先回跳，持续卡住再释放旧播放器换渲染', (tester) async {
    final fake = FakeVideo(total: const Duration(minutes: 2), loaded: const Duration(minutes: 2));
    VideoPlayerPlatform.instance = fake;
    var now = DateTime.utc(2026);
    var outputRefreshes = 0, addressReads = 0;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      if (call.method == 'refreshVideoOutput') outputRefreshes++;
      if (call.method != 'snapshot') return true;
      final id = (call.arguments as Map)['playerId'] as int;
      return {
        'timeControlStatus': 'playing', 'rate': 1.0,
        'nativePositionMs': fake.positions[id]?.inMilliseconds ?? 0,
        'likelyToKeepUp': true, 'bufferEmpty': false, 'externalPlayback': false,
        'videoSurface': id == 0 ? 'texture' : 'native-layer',
        'videoOutput': {'newVideoOutputBuffers': 2491, 'lastOutputTimeMs': 17000},
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeVideoBridge.channel, null));
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '画面输出', episodes: const ['第一集'], initialIndex: 0, now: () => now,
      nativeBridge: NativeVideoBridge(enabled: true), qualityLoader: (_) async => [],
      resolve: (_) async {
        addressReads++;
        return MediaLink(Uri.parse('https://video.test/signed'), {'Referer': 'https://watch.test/'});
      },
    )));
    await tester.pump();
    for (var second = 0; second < 16; second++) {
      fake.positions[0] = Duration(seconds: 20 + second);
      now = now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await flushPlatformFutures(tester);
      if (fake.urls.length == 2) break;
    }
    await flushPlatformFutures(tester);
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    expect(outputRefreshes, 1);
    expect(addressReads, 1);
    expect(fake.urls, ['https://video.test/signed', 'https://video.test/signed']);
    expect(fake.headers.last, {'Referer': 'https://watch.test/'});
    expect(fake.viewTypes, [VideoViewType.textureView, VideoViewType.platformView]);
    expect(fake.actions, containsAllInOrder(['seek:0:17000', 'dispose:0', 'create:1']));
    expect(fake.positions[1], const Duration(seconds: 17));
    expect(state.lastRecovery, 'video-output-native-layer');
    expect(state.reconnectAttempts, 0);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('进度拖动超过菜单时限仍显示预览，松手只执行一次 seek', (tester) async {
    final fake = FakeVideo(total: const Duration(minutes: 2), loaded: const Duration(minutes: 2));
    VideoPlayerPlatform.instance = fake;
    final messenger = tester.binding.defaultBinaryMessenger;
    final thumbnailPositions = <int>[];
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      if (call.method == 'thumbnail') {
        thumbnailPositions.add((call.arguments as Map)['positionMs'] as int);
        return base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGM0khNhYGBgYmBgYGBgAAAE+ABo2ePOuAAAAABJRU5ErkJggg==');
      }
      if (call.method == 'snapshot') return {};
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeVideoBridge.channel, null));
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '拖动预览', episodes: const ['第一集'], initialIndex: 0,
      nativeBridge: NativeVideoBridge(enabled: true), qualityLoader: (_) async => [],
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/stream.mp4'), {}),
    )));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('video-tap-surface')));
    await tester.pump();
    final slider = find.byKey(const ValueKey('video-scrub-slider'));
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(const Offset(150, 0));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const ValueKey('video-scrub-time')), findsOneWidget);
    expect(find.byKey(const ValueKey('video-scrub-preview')), findsOneWidget);
    expect(thumbnailPositions, isNotEmpty);
    expect(fake.positions[0], isNull);
    await gesture.up();
    await tester.pump();
    expect(fake.positions[0], greaterThan(const Duration(seconds: 60)));
    expect(find.byKey(const ValueKey('video-scrub-time')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('菜单隐藏时可滑动屏幕底部，松手后等待三秒收起菜单', (tester) async {
    final fake = FakeVideo(total: const Duration(seconds: 120));
    VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '底部滑动', episodes: const ['第一集'], initialIndex: 0,
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/play.mp4'), {}),
    )));
    await flushPlatformFutures(tester);
    fake.positions[0] = const Duration(seconds: 5);
    await tester.pump(const Duration(milliseconds: 500));
    final centerButton = find.byKey(const ValueKey('video-center-playback'));
    expect(centerButton, findsNothing);
    final swipe = find.byKey(const ValueKey('video-bottom-swipe'));
    final drag = await tester.startGesture(tester.getCenter(swipe));
    await drag.moveBy(const Offset(28, 0));
    await tester.pump();
    expect(tester.widget<VideoScrubBar>(find.byType(VideoScrubBar)).compact, isFalse);
    await drag.moveBy(const Offset(160, 0));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('video-scrub-time')), findsOneWidget);
    expect(fake.positions[0], const Duration(seconds: 5));
    await drag.up();
    await tester.pump();
    expect(fake.positions[0], greaterThan(const Duration(seconds: 15)));
    expect(centerButton, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2900));
    expect(centerButton, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 150));
    expect(centerButton, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await flushPlatformFutures(tester);
  });

  testWidgets('缓冲阶段显示实际收到的字节速度，恢复播放时自动隐藏', (tester) async {
    final fake = FakeVideo(total: const Duration(seconds: 120));
    VideoPlayerPlatform.instance = fake;
    var received = 0;
    var now = DateTime(2026, 11, 13);
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '缓冲状态', episodes: const ['第一集'], initialIndex: 0,
      now: () => now, receivedMediaBytes: () => received,
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/play.mp4'), {}),
    )));
    await flushPlatformFutures(tester);
    fake.positions[0] = const Duration(seconds: 5);
    await tester.pump(const Duration(milliseconds: 500));
    final status = find.byKey(const ValueKey('video-load-stage'));
    expect(status, findsNothing);
    fake.streams[0]!.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    await tester.pump();
    await tester.pump();
    expect(find.text('正在缓冲视频'), findsOneWidget);
    received += 512 * 1024;
    now = now.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('加载速度 512 KB/s'), findsOneWidget);
    fake.streams[0]!.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
    await tester.pump();
    await tester.pump();
    expect(status, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await flushPlatformFutures(tester);
  });

  testWidgets('手动下一集接管正在初始化的播放器，不重复取址或创建', (tester) async {
    final fake=FakeVideo();
    VideoPlayerPlatform.instance=fake;
    final pending=Completer<MediaLink>();
    final requested=<int>[];
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      title:'手动切集',episodes:const ['第一集','第二集'],initialIndex:0,earlyPreload:true,qualityLoader:(_)async=>[],
      resolve:(i){requested.add(i);return i==1?pending.future:Future.value(MediaLink(Uri.parse('https://video.test/0.mp4'),const {}));},
    )));
    for(var i=0;i<20;i++)await tester.pump(const Duration(milliseconds:30));
    expect(requested,[0,1]);
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(state.preparingPlayer,isNotNull);
    unawaited(state.open(1) as Future<void>);await tester.pump();
    pending.complete(MediaLink(Uri.parse('https://video.test/1.mp4'),const {}));
    for(var i=0;i<20;i++)await tester.pump(const Duration(milliseconds:30));
    expect(state.index,1);
    expect(state.lastHandoff,'promoted');
    expect(fake.urls,['https://video.test/0.mp4','https://video.test/1.mp4']);
    expect(requested,[0,1]);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('iOS 原生队列逐集预载，自动接播和跳到下一集都复用同一播放器', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    final requested = <int>[];
    final enqueued = <Map>[];
    final progress = <(int, Duration)>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    Map<String, Object> transition(int token, int durationMs) => {
      'type': 'changed', 'playerId': 0, 'token': token, 'durationMs': durationMs,
      'positionMs': 0, 'previousPositionMs': 10000, 'width': 720, 'height': 1280,
      'bufferedMs': [[0, 10000]],
    };
    Future<void> sendQueueEvent(Map<String, Object> values) => messenger.handlePlatformMessage(
      NativeVideoBridge.queueChannel.name,
      NativeVideoBridge.queueChannel.codec.encodeMethodCall(MethodCall('queueEvent', values)),
      (_) {},
    );
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'snapshot':
          return {'queueSupported': true};
        case 'enqueueNext':
          enqueued.add(args);
          return true;
        case 'advanceNext':
          return transition(args['token'] as int, 33000);
        default:
          return true;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeVideoBridge.channel, null));
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '原生队列', episodes: const ['第一集', '第二集', '第三集'], initialIndex: 0,
      nativeBridge: NativeVideoBridge(enabled: true),
      resolve: (i) async {
        requested.add(i);
        return MediaLink(Uri.parse('https://video.test/$i.m3u8'), {'Referer': 'https://watch.test/$i'});
      },
      onProgress: (i, position, _) => progress.add((i, position)),
    )));
    await flushPlatformFutures(tester);
    fake.positions[0] = const Duration(seconds: 1);
    await tester.pump(const Duration(seconds: 1));
    await flushPlatformFutures(tester);
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    final player = state.current as player_api.VideoPlayerController;
    expect(fake.urls, ['https://video.test/0.m3u8']);
    expect(requested, [0, 1]);
    expect(enqueued.single['uri'], 'https://video.test/1.m3u8');
    expect(enqueued.single['headers'], {'Referer': 'https://watch.test/1'});
    final firstToken = enqueued.single['token'] as int;

    fake.positions[0] = Duration.zero;
    await sendQueueEvent(transition(firstToken, 22000));
    await flushPlatformFutures(tester);
    expect(state.current, same(player));
    expect(state.index, 1);
    expect(player.value.duration, const Duration(seconds: 22));
    expect(progress, containsAllInOrder([(0, const Duration(seconds: 10)), (1, Duration.zero)]));

    fake.positions[0] = const Duration(seconds: 1);
    await tester.pump(const Duration(seconds: 1));
    await flushPlatformFutures(tester);
    expect(requested, [0, 1, 2]);
    expect(enqueued, hasLength(2));
    expect(enqueued.last['uri'], 'https://video.test/2.m3u8');
    fake.positions[0] = Duration.zero;
    unawaited(state.open(2) as Future<void>);
    await flushPlatformFutures(tester);
    expect(state.index, 2);
    expect(state.current, same(player));
    expect(player.value.duration, const Duration(seconds: 33));
    expect(fake.urls, hasLength(1));
    expect(fake.disposed, isEmpty);

    await sendQueueEvent({
      'type': 'details', 'playerId': 0, 'token': firstToken, 'durationMs': 99000,
    });
    await flushPlatformFutures(tester);
    expect(player.value.duration, const Duration(seconds: 33));
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
    expect(fake.disposed, [0]);
  });

  testWidgets('iOS 下一集无法入队时先释放本集，再创建播放器继续连播', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    final resolved = <int>[];
    final nativeCalls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(NativeVideoBridge.channel, (call) async {
      nativeCalls.add(call.method);
      if (call.method == 'snapshot') return {'queueSupported': true};
      return call.method != 'enqueueNext';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeVideoBridge.channel, null));
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '单播放器连播', episodes: const ['第一集', '第二集'], initialIndex: 0,
      nativeBridge: NativeVideoBridge(enabled: true),
      resolve: (i) async {
        resolved.add(i);
        return MediaLink(Uri.parse('https://video.test/$i.mp4'), const {});
      },
    )));
    await flushPlatformFutures(tester);
    fake.positions[0] = const Duration(seconds: 1);
    await tester.pump(const Duration(seconds: 1));
    await flushPlatformFutures(tester);
    expect(resolved, [0, 1]);
    expect(fake.urls, ['https://video.test/0.mp4']);
    expect(nativeCalls, contains('enqueueNext'));

    fake.streams[0]!.add(VideoEvent(eventType: VideoEventType.completed));
    await flushPlatformFutures(tester);
    expect(resolved, [0, 1]);
    expect(fake.urls, ['https://video.test/0.mp4', 'https://video.test/1.mp4']);
    expect(fake.actions, containsAllInOrder(['dispose:0', 'create:1']));
    expect(nativeCalls, isNot(contains('preroll')));
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
  });

  testWidgets('倍速菜单作用于当前播放器，快速选择以最后值为准，切集与重新打开都保留', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    Widget page()=>MaterialApp(home:SequenceVideoPage(title:'倍速回归',settingsKey:'speed-regression',episodes:const ['第一集','第二集'],initialIndex:0,
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/$i.mp4'),const {})));
    await tester.pumpWidget(page());for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    await tester.tap(find.byKey(const ValueKey('video-tap-surface')));await tester.pump();
    await tester.tap(find.byTooltip('播放速度'));await tester.pumpAndSettle();
    await tester.tap(find.text('2.0 倍速'));await tester.pumpAndSettle();
    final dynamic state=tester.state(find.byType(SequenceVideoPage));expect(state.speed,2);expect(fake.speeds[0],2);
    unawaited(state.setSpeed(1.5) as Future<void>);unawaited(state.setSpeed(3.0) as Future<void>);
    unawaited(state.open(1) as Future<void>);for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(state.speed,3);expect(state.current.value.playbackSpeed,3);expect(fake.speeds[1],3);
    final prefs=await SharedPreferences.getInstance();expect(prefs.getDouble('qread.sequence.skip.v1.speed-regression.speed'),3);
    await tester.pumpWidget(const SizedBox());await tester.pump();await tester.pumpWidget(page());
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic reopened=tester.state(find.byType(SequenceVideoPage));expect(reopened.speed,3);expect(reopened.current.value.playbackSpeed,3);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('长按临时 2 倍速，松手、取消、退出前台和切集恢复所选速度', (tester) async {
    const preference = 'qread.sequence.skip.v1.hold-speed-test.speed';
    SharedPreferences.setMockInitialValues({preference: 1.5});
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '长按倍速', settingsKey: 'hold-speed-test',
      episodes: const ['第一集', '第二集'], initialIndex: 0,
      resolve: (episode) async => MediaLink(Uri.https('video.test', '/$episode.mp4'), const {}),
    )));
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    final surface = find.byKey(const ValueKey('video-tap-surface'));
    final hint = find.text('2 倍速播放中');
    final dynamic state = tester.state(find.byType(SequenceVideoPage));
    final prefs = await SharedPreferences.getInstance();

    Future<TestGesture> hold() async {
      final gesture = await tester.startGesture(tester.getCenter(surface));
      await tester.pump(const Duration(milliseconds: 250));
      expect(hint, findsNothing);
      expect(state.current.value.playbackSpeed, 1.5);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(hint, findsOneWidget);
      expect(state.current.value.playbackSpeed, 2.0);
      expect(prefs.getDouble(preference), 1.5);
      return gesture;
    }

    Future<void> expectRestored() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(hint, findsNothing);
      expect(state.current.value.playbackSpeed, 1.5);
      expect(prefs.getDouble(preference), 1.5);
    }

    var gesture = await hold();
    expect(fake.speeds[0], 2.0);
    await gesture.up();
    await expectRestored();
    expect(fake.speeds[0], 1.5);

    gesture = await hold();
    await gesture.cancel();
    await expectRestored();

    gesture = await hold();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await expectRestored();
    await gesture.cancel();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    gesture = await hold();
    unawaited(state.open(1) as Future<void>);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    await gesture.up();
    await expectRestored();
    expect(state.index, 1);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('直播长按不会改动播放速度', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '直播手势', episodes: const ['频道'], initialIndex: 0, isLive: true,
      resolve: (_) async => MediaLink(Uri.https('video.test', '/live.m3u8'), const {}),
    )));
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    final surface = find.byKey(const ValueKey('video-tap-surface'));
    final gesture = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('2 倍速播放中'), findsNothing);
    expect(fake.speeds.values.every((speed) => speed == 1.0), isTrue);
    await gesture.up();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('缓冲不足时提前获取下一集地址但不创建第二个解码器', (tester) async {
    SharedPreferences.setMockInitialValues({'qiye.video.preload-buffer-seconds.v1': 100});
    final fake=FakeVideo(total:const Duration(seconds:120),loaded:const Duration(seconds:3));VideoPlayerPlatform.instance=fake;
    final resolved=<int>[];
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(title:'两阶段准备',episodes:const ['第一集','第二集'],initialIndex:0,
      resolve:(i)async{resolved.add(i);return MediaLink(Uri.parse('https://video.test/$i.mp4'),const {});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    fake.positions[0]=const Duration(seconds:80);await tester.pump(const Duration(milliseconds:600));
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.bufferingUpdate,
      buffered:[DurationRange(const Duration(seconds:80),const Duration(seconds:83))]));
    for(var i=0;i<8;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(resolved,contains(1));expect(fake.urls.length,1);
    final dynamic state=tester.state(find.byType(SequenceVideoPage));expect(state.prepared,isNull);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('短视频片头片尾之和超过时长时不连续跳集', (tester) async {
    SharedPreferences.setMockInitialValues({'qread.sequence.skip.v1.short-range.intro':9,'qread.sequence.skip.v1.short-range.outro':3});
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(title:'短视频范围',settingsKey:'short-range',episodes:const ['第一集','第二集'],initialIndex:0,
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/$i.mp4'),const {}))));
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));expect(state.index,0);expect(state.current.value.position,Duration.zero);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('默认直连；当前集缓冲耗尽撤掉下一集，缓冲恢复后再准备', (tester)async{
    final fake=FakeVideo(total:const Duration(seconds:135),loaded:const Duration(seconds:135));
    VideoPlayerPlatform.instance=fake;var now=DateTime.utc(2026);
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(now:()=>now,title:'当前集优先',
      episodes:const ['一','二'],initialIndex:0,initialPosition:const Duration(seconds:100),qualityLoader:(_)async=>[],
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/$i.mp4'),const {}))));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(fake.urls.first,'https://video.test/0.mp4');expect(state.preparedIndex,1);
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.bufferingUpdate,
      buffered:[DurationRange(Duration.zero,const Duration(milliseconds:100046))]));
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.bufferingStart));await tester.pump();
    await flushPlatformFutures(tester);expect(state.prepared,isNull);expect(fake.disposed,contains(1));
    expect(state.compatibilityMode,false);expect(state.reconnectAttempts,0);
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.bufferingUpdate,
      buffered:[DurationRange(Duration.zero,const Duration(seconds:135))]));
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.bufferingEnd));await tester.pump();
    now=now.add(const Duration(seconds:9));await tester.pump(const Duration(seconds:1));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(state.preparedIndex,1);expect(fake.urls.length,3);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('兼容播放暂缓预载后仍能准备并直接复用下一集', (tester)async{
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;var now=DateTime.utc(2026);
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(now:()=>now,title:'兼容连播',
      episodes:const ['一','二'],initialIndex:0,qualityLoader:(_)async=>[],
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/$i.mp4'),const {}))));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    unawaited(state.recoverPlayback(manualCompatibility:true) as Future<void>);
    await flushPlatformFutures(tester);
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(state.compatibilityMode,true);expect(state.mayPreload,true);expect(state.prepared,isNull);
    now=now.add(const Duration(seconds:16));await tester.pump(const Duration(seconds:1));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(state.preparedIndex,1);final before=fake.urls.length;
    fake.streams[before-2]!.add(VideoEvent(eventType:VideoEventType.completed));
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(state.index,1);expect(fake.urls.length,before,reason:'切集复用已预热的播放器，不临时重建');
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('正在解析时短暂打开控制中心，不取消本集初始化', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final pending=Completer<MediaLink>();
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      title:'短暂失焦',episodes:const ['第一集'],initialIndex:0,qualityLoader:(_)async=>[],resolve:(_)=>pending.future)));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);await tester.pump();
    pending.complete(MediaLink(Uri.parse('https://video.test/one.mp4'),const {}));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(state.error,isNull);expect(state.current.value.isInitialized,true);expect(state.sourceEpoch,0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('后台连接失效时返回前台刷新当前集，恢复进度但保持暂停', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;var refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      title:'恢复失效连接',episodes:const ['第一集'],initialIndex:0,initialPosition:const Duration(seconds:3),qualityLoader:(_)async=>[],
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/old.mp4'),const {}),
      refresh:(i)async{refreshes++;return MediaLink(Uri.parse('https://video.test/fresh.mp4'),const {});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);await tester.pump();
    fake.streams[0]!.addError(PlatformException(code:'VideoError',message:'network disconnected'));await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(refreshes,1);expect(fake.urls.last,'https://video.test/fresh.mp4');
    expect(fake.positions[1],const Duration(seconds:3));expect(fake.played,isNot(contains(1)));
    expect(state.compatibilityMode,false);expect(state.error,isNull);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('后台数小时后保留当前集，下一集强制取新地址与请求头，恢复时不自动播放', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    var time=DateTime.utc(2026),refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      now:()=>time,title:'隔夜恢复',episodes:const ['第一集','第二集'],initialIndex:0,
      initialPosition:const Duration(seconds:3),qualityLoader:(_)async=>[],
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/old$i.mp4'),const {'X-Session':'old'}),
      refresh:(i)async{refreshes++;return MediaLink(Uri.parse('https://video.test/fresh$i.mp4'),const {'X-Session':'fresh'});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(fake.urls.length,2);final before=fake.played.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);await tester.pump();
    expect(state.sourceEpoch,1);expect(state.healthTimer,isNull);expect(state.prepared,isNull);
    time=time.add(const Duration(hours:8));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    expect(fake.played.length,before);expect(fake.disposed, isNot(contains(0)));
    expect(state.current.value.position,const Duration(seconds:3));
    unawaited(state.open(1) as Future<void>);
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(refreshes,1);expect(fake.urls.last,'https://video.test/fresh1.mp4');
    expect(fake.headers.last,{'X-Session':'fresh'});expect(state.index,1);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('后台取消未完成的预解析，返回后切集不等待旧任务且旧结果不能覆盖新地址', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final pending=Completer<MediaLink>();var refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      title:'取消旧预载',episodes:const ['第一集','第二集'],initialIndex:0,qualityLoader:(_)async=>[],
      resolve:(i)=>i==0?Future.value(MediaLink(Uri.parse('https://video.test/current.mp4'),const {})):pending.future,
      refresh:(i)async{refreshes++;return MediaLink(Uri.parse('https://video.test/fresh.mp4'),const {});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    expect(state.preparing,isNotNull);
    unawaited(state.open(1) as Future<void>);await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    unawaited(state.open(1) as Future<void>);
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(refreshes,1);expect(state.index,1);expect(fake.urls.last,'https://video.test/fresh.mp4');
    pending.complete(MediaLink(Uri.parse('https://video.test/expired.mp4'),const {}));
    for(var i=0;i<10;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(fake.urls, isNot(contains('https://video.test/expired.mp4')));
    expect(state.links[1].uri.toString(),'https://video.test/fresh.mp4');
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('短暂 inactive 不销毁预载，签名即将过期的已初始化播放器不能直接复用', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    var time=DateTime.fromMillisecondsSinceEpoch(1800000000000),reads=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      now:()=>time,title:'到期检查',episodes:const ['第一集','第二集'],initialIndex:0,qualityLoader:(_)async=>[],
      resolve:(i)async{if(i==1)reads++;return MediaLink(Uri.parse('https://video.test/$i.mp4?exp=${1800000010+reads*10}'),const {});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    final dynamic state=tester.state(find.byType(SequenceVideoPage));
    final next=state.prepared;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    expect(state.sourceEpoch,0);expect(identical(next,state.prepared),true);
    time=time.add(const Duration(seconds:18));
    unawaited(state.open(1) as Future<void>);
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(reads,2);expect(fake.urls.length,3);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });

  testWidgets('播放进度静止且无错误事件时，刷新本集并限制自动重试次数', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    var time=DateTime.utc(2026),refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      now:()=>time,title:'静止恢复',episodes:const ['第一集'],initialIndex:0,initialPosition:const Duration(seconds:3),
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/old.mp4'),const {}),
      refresh:(i)async{refreshes++;return MediaLink(Uri.parse('https://video.test/fresh$refreshes.mp4'),const {});} )));
    for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    for(var attempt=0;attempt<3;attempt++){
      time=time.add(const Duration(seconds:1));await tester.pump(const Duration(seconds:1));
      time=time.add(const Duration(seconds:21));await tester.pump(const Duration(seconds:1));
      await tester.pump(const Duration(seconds:2));
      for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    }
    expect(refreshes,2);expect(fake.urls,contains('https://video.test/fresh2.mp4'));
    expect(fake.positions[fake.urls.length-1],const Duration(seconds:3));
    expect(find.text('播放持续停滞，请重试或切换线路'),findsOneWidget);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });
  testWidgets('后台取消进行中的刷新，回到前台不被旧请求自动播放', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final pending=Completer<MediaLink>();var time=DateTime.utc(2026),refreshes=0;
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,
      now:()=>time,title:'后台取消',episodes:const ['第一集'],initialIndex:0,
      resolve:(i)async=>MediaLink(Uri.parse('https://video.test/old.mp4'),const {}),
      refresh:(i){refreshes++;return pending.future;})));
    for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    time=time.add(const Duration(seconds:1));await tester.pump(const Duration(seconds:1));
    time=time.add(const Duration(seconds:21));await tester.pump(const Duration(seconds:1));
    await tester.pump(const Duration(seconds:1));expect(refreshes,1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);await tester.pump();
    pending.complete(MediaLink(Uri.parse('https://video.test/stale.mp4'),const {}));
    for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    expect(fake.urls.length,1);expect(find.byType(CircularProgressIndicator),findsNothing);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });
  testWidgets('native player disposal reaches the platform backend', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final controller=player_api.VideoPlayerController.networkUrl(Uri.parse('https://video.test/dispose.mp4'));
    unawaited(controller.initialize());
    for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    expect(controller.value.isInitialized,true);
    var done=false;unawaited(controller.dispose().then((_){done=true;}));
    await flushPlatformFutures(tester);
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(done,true,reason:jsonEncode({'platformDisposal':fake.disposed,'actions':fake.actions}));
    expect(fake.disposed,contains(0));
  });
  testWidgets('stalled cached video retries the identical URL and headers without preloaded players', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    var time=DateTime.utc(2026),refreshes=0;
    final resolved=<int>[];
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(
      enableDeviceCache:true,now:()=>time,title:'同址兼容',episodes:const ['第一集','第二集','第三集'],initialIndex:0,
      initialPosition:const Duration(seconds:3),qualityLoader:(_)async=>[],
      resolve:(i)async{resolved.add(i);return MediaLink(Uri.parse('https://video.test/$i.mp4?signature=private'),{'Referer':'https://book.test/episode','Cookie':'session=secret'});},
      refresh:(i)async{refreshes++;return MediaLink(Uri.parse('https://video.test/fresh.mp4'),const {});} )));
    for(var i=0;i<15;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(fake.urls.length,2);expect(fake.urls.first,startsWith('http://127.0.0.1:'));
    time=time.add(const Duration(seconds:1));await tester.pump(const Duration(seconds:1));
    time=time.add(const Duration(seconds:21));await tester.pump(const Duration(seconds:1));
    await tester.pump(const Duration(seconds:2));
    await flushPlatformFutures(tester);
    for(var i=0;i<60;i++){await tester.pump(const Duration(milliseconds:100));}
    expect(fake.urls.last,'https://video.test/0.mp4?signature=private',reason:jsonEncode({'state':(tester.state(find.byType(SequenceVideoPage)) as dynamic).playbackSnapshot(),'tracked':(tester.state(find.byType(SequenceVideoPage)) as dynamic).playerLinks.length,'actions':fake.actions}));expect(refreshes,0);
    expect(fake.headers.last,{'Referer':'https://book.test/episode','Cookie':'session=secret'});
    expect(fake.positions[fake.urls.length-1],const Duration(seconds:3));
    final created=fake.actions.indexOf('create:2');
    expect(fake.actions.indexOf('dispose:0'),lessThan(created));expect(fake.actions.indexOf('dispose:1'),lessThan(created));
    expect(fake.urls.length,3);expect(resolved.toSet(),{0,1});
    fake.streams[2]!.add(VideoEvent(eventType:VideoEventType.completed));
    for(var i=0;i<20;i++){await tester.pump(const Duration(milliseconds:30));}
    expect(fake.urls.last,'https://video.test/1.mp4?signature=private');expect(fake.urls.length,4);
    await tester.pumpWidget(const SizedBox());await tester.pump();
  });
  testWidgets('manual compatibility and copyable diagnostics omit URLs and credentials', (tester) async {
    final fake=FakeVideo();VideoPlayerPlatform.instance=fake;
    final copied=<String>[];
    const updateChannel=MethodChannel('qiye/app_update');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(updateChannel,(call)async=>
      {'version':'0.9.2','build':'15','bundleId':'net.minyue.qiyeReader'});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,(call)async{
      if(call.method=='Clipboard.setData')copied.add((call.arguments as Map)['text'] as String);
      return null;
    });
    await tester.pumpWidget(MaterialApp(home:SequenceVideoPage(enableDeviceCache:false,title:'隐私诊断',
      episodes:const ['第一集'],initialIndex:0,qualityLoader:(_)async=>[],
      resolve:(_)async=>MediaLink(Uri.parse('https://video.test/movie.mp4?token=private-token'),{'Authorization':'Bearer private-auth'}))));
    for(var i=0;i<12;i++){await tester.pump(const Duration(milliseconds:20));}
    await tester.tap(find.byKey(const ValueKey('video-tap-surface')));await tester.pump();
    await tester.tap(find.byTooltip('播放排查'));await tester.pumpAndSettle();
    await tester.tap(find.text('兼容播放'));await tester.pump();
    await flushPlatformFutures(tester);await tester.pumpAndSettle();
    expect(fake.urls.length,2);expect(fake.disposed,contains(0),reason:jsonEncode({'state':(tester.state(find.byType(SequenceVideoPage)) as dynamic).playbackSnapshot(),'tracked':(tester.state(find.byType(SequenceVideoPage)) as dynamic).playerLinks.length,'actions':fake.actions}));
    await tester.tap(find.byTooltip('播放排查'));await tester.pumpAndSettle();
    await tester.tap(find.text('播放诊断'));await tester.pump();
    await flushPlatformFutures(tester);await tester.pumpAndSettle();
    await tester.tap(find.text('复制诊断'));await tester.pump();
    await flushPlatformFutures(tester);await tester.pumpAndSettle();
    expect(copied.length,1);final report=jsonDecode(copied.single) as Map;
    expect((report['playback'] as Map)['mode'],'compatibility');
    for(final secret in ['private-token','private-auth','video.test','Bearer','Authorization'])expect(copied.single,isNot(contains(secret)));
    await tester.pumpWidget(const SizedBox());await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,null);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(updateChannel,null);
  });
  testWidgets('自动预载下一集并在全屏内接集，不重复解析', (tester) async {
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    final resolved = <int>[];
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false, title: '测试',
      episodes: const ['第一集', '第二集'], initialIndex: 0,
      resolve: (i) async { resolved.add(i); return MediaLink(Uri.parse('https://video.test/$i.mp4'), const {}); })));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    expect(resolved, [0, 1]); expect(fake.urls.length, 2); expect(fake.played, contains(0));
    expect(find.byTooltip('退出全屏'), findsNothing);
    await tester.tapAt(const Offset(15, 200)); await tester.pump();
    expect(find.byTooltip('退出全屏'), findsOneWidget);
    fake.streams[0]!.add(VideoEvent(eventType: VideoEventType.completed));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    expect(fake.played, contains(1)); expect(resolved, [0, 1]);
    expect(find.text('第二集'), findsOneWidget); expect(find.byTooltip('退出全屏'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });
  testWidgets('长集播放超过 45 秒后，健康的下一集播放器仍直接复用', (tester) async {
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    var time = DateTime(2026, 10, 31);
    final resolved = <int>[];
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false,
      now: () => time, title: '长集回归', episodes: const ['第一集', '第二集'], initialIndex: 0,
      resolve: (i) async { resolved.add(i); return MediaLink(Uri.parse('https://video.test/$i.mp4'), const {}); })));
    for (var i=0;i<15;i++) { await tester.pump(const Duration(milliseconds:30)); }
    expect(fake.urls.length, 2);
    time = time.add(const Duration(minutes:20));
    fake.streams[0]!.add(VideoEvent(eventType:VideoEventType.completed));
    for (var i=0;i<15;i++) { await tester.pump(const Duration(milliseconds:30)); }
    expect(fake.urls.length, 2); expect(resolved, [0,1]); expect(fake.played, contains(1));
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });

  testWidgets('预载和切换失败后重试目标集，而不是重播上一集', (tester) async {
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    var attempts = 0;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false, title: '测试',
      episodes: const ['第一集', '第二集'], initialIndex: 0,
      resolve: (i) async {
        if (i == 1 && ++attempts <= 2) throw const FormatException('暂时不可用');
        return MediaLink(Uri.parse('https://video.test/$i.mp4'), const {});
      })));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    fake.streams[0]!.add(VideoEvent(eventType: VideoEventType.completed));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    expect(find.text('重试'), findsOneWidget);
    await tester.tap(find.text('重试'));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    await tester.tap(find.byKey(const ValueKey('video-tap-surface'))); await tester.pump();
    expect(find.text('第二集'), findsOneWidget);
    expect(fake.urls.last, 'https://video.test/1.mp4');
    expect(attempts, 3);
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });
  testWidgets('无弹幕时隐藏菜单，保留播放暂停、选集和投屏', (tester) async {
    final fake = FakeVideo();
    VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(
      title: '播放控制', episodes: const ['第一集'], initialIndex: 0,
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/master.mp4'), const {}),
    )));
    await flushPlatformFutures(tester);
    await tester.tap(find.byKey(const ValueKey('video-tap-surface')));
    await tester.pump();
    expect(find.byTooltip('AirPlay 投屏'), findsOneWidget);
    expect(find.byTooltip('选集'), findsOneWidget);
    expect(find.byTooltip('弹幕设置'), findsNothing);
    expect(find.text('画质 · 自动'), findsNothing);
    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    expect(find.byTooltip('播放'), findsOneWidget);
    expect(fake.urls, ['https://video.test/master.mp4']);
    await tester.pumpWidget(const SizedBox());
    await flushPlatformFutures(tester);
  });

  testWidgets('网络中断后从原进度重连，连续失败最多自动重连两次', (tester) async {
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false, title: '测试',
      episodes: const ['第一集'], initialIndex: 0,
      resolve: (_) async => MediaLink(Uri.parse('https://video.test/one.mp4'), const {}),
      qualityLoader: (_) async => [])));
    for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    fake.positions[0] = const Duration(seconds: 4);
    await tester.pump(const Duration(milliseconds: 600)); await tester.pump();
    for (var failure = 0; failure < 3; failure++) {
      fake.streams[failure]!.addError(PlatformException(code: 'VideoError', message: '网络连接已中断'));
      await tester.pump(); await tester.pump(const Duration(seconds: 2));
      for (var i = 0; i < 12; i++) { await tester.pump(const Duration(milliseconds: 20)); }
    }
    expect(fake.urls.length, 3); expect(fake.positions[1], const Duration(seconds: 4));
    expect(fake.positions[2], const Duration(seconds: 4));
    expect(find.text('视频连接中断，请重试'), findsOneWidget);
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });

  testWidgets('当前集优先，只准备紧接的下一集，避免同时解析后续多集', (tester) async {
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    final resolved = <int>[];
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false, title: '连续短剧',
      episodes: List.generate(7, (i) => '第${i + 1}集'), initialIndex: 0,
      settingsKey: 'drama:prefetch-window',
      resolve: (i) async {
        resolved.add(i);
        return MediaLink(Uri.parse('https://video.test/$i.mp4'), const {});
      })));
    for (var i = 0; i < 20; i++) { await tester.pump(const Duration(milliseconds: 30)); }
    expect(resolved.toSet(), {0, 1});
    expect(fake.urls.length, 2);
    expect(fake.played, contains(0));
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });

  testWidgets('按剧集记忆片头秒数并自动跳过片尾进入下一集', (tester) async {
    SharedPreferences.setMockInitialValues({
      'qread.sequence.skip.v1.drama:skip-test.intro': 3,
      'qread.sequence.skip.v1.drama:skip-test.outro': 3,
      'qread.sequence.skip.v1.drama:skip-test.autoIntro': true,
      'qread.sequence.skip.v1.drama:skip-test.autoOutro': true,
    });
    final fake = FakeVideo(); VideoPlayerPlatform.instance = fake;
    await tester.pumpWidget(MaterialApp(home: SequenceVideoPage(enableDeviceCache: false, title: '自动跳过测试',
      episodes: const ['第一集', '第二集'], initialIndex: 0, settingsKey: 'drama:skip-test',
      resolve: (i) async => MediaLink(Uri.parse('https://video.test/$i.mp4'), const {}))));
    for (var i = 0; i < 20; i++) { await tester.pump(const Duration(milliseconds: 30)); }
    expect(fake.positions[0], const Duration(seconds: 3));
    fake.positions[0] = const Duration(seconds: 7);
    await tester.pump(const Duration(seconds: 3));
    await tester.tapAt(const Offset(15, 200)); await tester.pump();
    expect(find.text('第二集'), findsOneWidget);
    expect(fake.played, contains(1));
    await tester.pumpWidget(const SizedBox()); await tester.pump();
  });

}

