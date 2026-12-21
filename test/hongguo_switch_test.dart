import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:qread_plus/hongguo_switch.dart';
import 'package:qread_plus/models.dart';
import 'package:qread_plus/request_scope.dart';

void main() {
  final a = MediaLink(Uri.parse('https://example.test/a'), const {});
  final b = MediaLink(Uri.parse('https://example.test/b'), const {});
  test('first episode uses only its authoritative series and episode, never list order', () {
    final uri = Uri.https('hongguoduanju.com', '/player/1234');
    String token(int index, String id) => jsonEncode({'seriesId':'1234','index':index,'videoId':id});
    final plan = HongguoSwitchPlan.parse('1234', token(1,''), uri)!;
    expect(plan.ready, isFalse);
    expect(HongguoSwitchPlan.parse('1234',token(2,''),uri), isNull);
    expect(HongguoSwitchPlan.parse('1234',token(1,'1111'),uri), isNull);
    expect(HongguoSwitchPlan.parse('1234',token(1,'1111'),Uri.parse('$uri/2222')), isNull);
    expect(HongguoSwitchPlan.parse('1234',token(1,''),Uri.parse('$uri/5678'))!.ready,isTrue);
    for (final row in [('9999',1,'5678',true),('1234',2,'5678',true),
        ('1234',1,'no-id',true),('1234',1,'5678',false)]) {
      plan.confirmFirst(row.$1,row.$2,row.$3,row.$4);
      expect(plan.ready, isFalse);
    }
    plan.confirmFirst('1234',1,'5678',true);
    expect(plan.ready, isTrue);
    expect(sameHongguoEpisode('1234',plan.token,jsonEncode({
      'qiyeGuo':'rev','dramaId':'hongguo:1234',
      'chapter':{'id':'hongguo:1234:5678','source':'hongguo','currentEpisode':1},
    }),'rev'), isTrue);
  });
  testWidgets('slow directory cannot trigger standby until the first episode is known', (tester) async {
    for (final confirmed in [true,false]) {
      final primary = Completer<MediaLink>();
      var ready = false, starts = 0;
      final job = firstHongguoMedia(primary:(_,progress) => primary.future,
        standby:(_) async {starts++; return b;},canStart:()=>ready,
        cancelled:()=>false,retryable:(_)=>true,release:(_)async{});
      await tester.pump(const Duration(seconds:2));
      expect(starts,0);
      ready = confirmed;
      final check = expectLater(job, confirmed ? completion(same(b)) : throwsStateError);
      primary.completeError(StateError('empty'));
      await tester.pump();
      await check;
      expect(starts,confirmed ? 1 : 0);
    }
  });
  test('standby needs same revision, exact series, episode ID and order', () {
    final primary = jsonEncode({'seriesId':'1234','index':2,'videoId':'5678'});
    bool matches({String id = '5678', int order = 2, String revision = 'rev'}) =>
        sameHongguoEpisode('1234', primary, jsonEncode({
          'dramaId':'hongguo:1234', 'qiyeGuo':revision,
          'chapter':{'id':'hongguo:1234:$id','source':'hongguo','currentEpisode':order},
        }), 'rev');
    expect(matches(), isTrue);
    expect(matches(id:'9999'), isFalse);
    expect(matches(order:1), isFalse);
    expect(matches(revision:'other'), isFalse);
    expect(sameHongguoEpisode('1234', primary, 'bad', 'rev'), isFalse);
  });
  test('only proven, foreground inherited local empty waits may use standby', () {
    const empty = {'route':'video-tab','httpStatus':200,'responseBytes':0,'outcome':'empty'};
    const code = 'hongguo-model-anonymous_limited';
    const proof = <String,Object?>{'cachedLocalEmpty':true, 'speculative':false,
      'coolingDown':true,'retryAfterMs':2007,'attempts':[empty,empty]};
    expect(localEmptyHongguo(code,proof),isFalse);
    expect(recoverableHongguo(code,proof),isTrue);
    expect(hongguoLocalWait(code,proof),const Duration(milliseconds:2007));
    for(final change in <Map<String,Object?>>[
      {'cachedLocalEmpty':false},{'localEmptyCooldown':true},{'speculative':true},
      {'retryAfterMs':5001},{'retryAfterMs':-1},{'coolingDown':false},
      {'attempts':[empty, {...empty, 'outcome':'invalid_response'}]},
      for(final status in [401,402,403,429,451]) {'attempts':[empty,{...empty,'httpStatus':status}]},
    ]) {
      expect(hongguoLocalWait(code,{...proof,...change}),isNull);
      expect(recoverableHongguo(code,{...proof,...change}),isFalse);
    }
  });
  test('only SDK-proven local empty cooldown is recoverable', () {
    const empty = {'route':'mobile-v5','httpStatus':200,'responseBytes':0,'outcome':'empty'};
    const code = 'hongguo-model-anonymous_limited';
    const proof = <String,Object?>{'localEmptyCooldown':true, 'speculative':false,
      'coolingDown':false,'retryAfterMs':5000,'attempts':[empty,empty]};
    expect(recoverableHongguo(code,proof),isTrue);
    for(final change in <Map<String,Object?>>[
      {'localEmptyCooldown':false},{'speculative':true},{'coolingDown':true},
      {'retryAfterMs':30000},{'attempts':[empty]},
      {'attempts':[empty,{...empty,'responseBytes':10}]},
      for(final status in [401,402,403,429,451])
        {'attempts':[empty,{...empty,'httpStatus':status}]},
    ]) {
      expect(recoverableHongguo(code,{...proof,...change}),isFalse);
    }
    expect(recoverableHongguo('hongguo-model-rate_limited',proof),isFalse);
  });
  test('restricted responses, rate limits and cancellations never trigger retries', () {
    expect(recoverableHongguo('hongguo-model-timeout', const {}),isTrue);
    expect(recoverableHongguo('hongguo-media-http-503', const {}),isTrue);
    for (final code in ['anonymous_limited','rate_limited','device_rejected','drm_protected','signature_rejected','cancelled']) {
      expect(recoverableHongguo('hongguo-model-$code', const {}),isFalse);
    }
    for (final status in [401,403,429,451]) {
      expect(recoverableHongguo('hongguo-model-timeout', {'attempts':[{'httpStatus':status}]}),isFalse);
    }
    expect(recoverableHongguo('hongguo-model-timeout', const {'retryAfterMs':10}),isFalse);
  });
  test('only a complete numbered public directory can skip a slow supplement', () {
    Map<String,dynamic> page(List<String> ids) => {'list':[{
      'vod_id':'1234','vod_name':'全集','vod_remarks':'2集',
      'qiye_lanes':[{'episodes':[for(var i=0;i<ids.length;i++)
        {'token':jsonEncode({'seriesId':'1234','index':i+1,'videoId':ids[i]})}]}],
    }]};
    expect(completeHongguoDirectory(page(['1234','5678']),'1234'),isTrue);
    expect(completeHongguoDirectory(page(['1234']),'1234'),isFalse);
    expect(completeHongguoDirectory(page(['1234','1234']),'1234'),isFalse);
    expect(completeHongguoDirectory(page(['1234','5678']),'9999'),isFalse);
  });
  test('directory requests coalesce and backoff is scoped to a revision', () async {
    final cache=HongguoStandbyCache<int>();
    var count=0;
    Future<int> fetch() async => ++count;
    expect(await Future.wait([cache.load('A',fetch),cache.load('A',fetch)]),[1,1]);
    cache.backoff('A');
    expect(cache.cooling('A'),isTrue);
    expect(await cache.load('B',fetch),2);
  });
  testWidgets('healthy or progressing playback never requests a second source', (tester) async {
    final pending = Completer<MediaLink>();
    var calls=0;
    final job=firstHongguoMedia(primary:(stop,progress){progress();return pending.future;},
      standby:(_) async {calls++;return b;},cancelled:()=>false,retryable:(_)=>true,release:(_)async{});
    await tester.pump(const Duration(seconds:4));
    expect(calls,0);
    pending.complete(a);
    await tester.pump();
    expect(await job,same(a));
  });
  testWidgets('one slow request at 1800ms, losing file released, late response ignored', (tester) async {
    final pending=Completer<MediaLink>();
    var calls=0;
    final freed=<MediaLink>[];
    final job=firstHongguoMedia(primary:(_,progress)=>pending.future,
      standby:(_)async{calls++;return b;},cancelled:()=>false,retryable:(_)=>true,
      release:(link)async{freed.add(link);});
    await tester.pump(const Duration(milliseconds:1799));
    expect(calls,0);
    await tester.pump(const Duration(milliseconds:1));
    expect(calls,1);
    expect(await job,same(b));
    pending.complete(a);
    await tester.pump();
    expect(freed,[a]);
  });
  test('retryable failure switches immediately, restricted response is terminal',() async {
    var calls=0;
    Future<MediaLink> request(bool permitted)=>firstHongguoMedia(
      primary:(_,progress)async=>throw const FormatException('rejected'),
      standby:(_)async{calls++;return b;},cancelled:()=>false,retryable:(_)=>permitted,
      slow:const Duration(minutes:1),release:(_)async{});
    await expectLater(request(false),throwsFormatException);
    expect(await request(true),same(b));
    expect(calls,1);
  });
  test('a stale episode cannot start its fallback',() async {
    await expectLater(firstHongguoMedia(primary:(_,progress)async=>a,
      standby:(_)async=>throw StateError('unexpected'),cancelled:()=>true,retryable:(_)=>true,
      release:(_)async{}),throwsA(isA<RequestCancelled>()));
  });
}
