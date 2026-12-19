import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qread_plus/sorani_account.dart';
import 'package:qread_plus/sorani_page.dart';
import 'package:qread_plus/film_backend.dart';
import 'package:qread_plus/models.dart';

void main() {
  test('authenticated Sorani directory retains all eligible episode IDs despite duplicate labels',() async {
    final requests=<String>[];
    final client=MockClient((req)async{
      requests.add(req.url.path);
      expect(req.headers['Authorization'],'Bearer own');
      expect(req.followRedirects,isFalse);
      return http.Response.bytes(utf8.encode(jsonEncode({'data':{
        'id':7,'title':'测试','episodes':[
          {'id':83,'title':'正片','episodeOrder':3},
          {'id':81,'title':'正片','episodeOrder':1},
          {'id':82,'title':'正片','episodeOrder':2},
          {'id':84,'enabled':false},
          {'id':82,'title':'正片','episodeOrder':2},
        ],
      }})),200);
    });
    final account=SoraniAccount('owner','source',()async=>true,
      transport:client,read:()async=>jsonEncode({'token':'own','refreshToken':'renew'}));
    final result=await account.authenticatedDetail('7');
    expect(requests.single,'/sorani-cms/api/video/7');
    final film=FilmBackend.soraniDirectory('7',result!,managed:true);
    expect(film.lanes.single.episodes.map((e)=>SoraniAccount.episodeId('7',jsonDecode(e.token))),
        ['81','82','83']);
    expect(film.lanes.single.episodes.map((e)=>e.uri).toSet(),hasLength(3));
    expect(()=>FilmBackend.soraniDirectory('8',result,managed:true),throwsFormatException);
    expect(()=>SoraniAccount.mediaFrom({'canPlay':false,'playUrl':'https://cdn.example/2.mp4'}),throwsFormatException);
  });

  test('Sorani scopes storage and only plays an exact chapter from the same series',() {
    SoraniAccount account(String scope,String source)=>SoraniAccount(scope,source,()async=>true);
    expect(account('owner','x').key,isNot(account('other','x').key));
    expect(account('owner','x').key,isNot(account('owner','y').key));
    final task={'dramaId':'sorani:7','chapter':{'id':'sorani:7:17','source':'sorani','videoUrl':'sorani-play://17'}};
    expect(SoraniAccount.episodeId('7',task),'17');
    expect(SoraniAccount.episodeId('6',task),isNull);
    expect(SoraniAccount.episodeId('7',{...task,'chapter':{'id':'sorani:7:17','source':'other'}}),isNull);
  });

  test('Guest denial, secure session renewal and logout do not leak bearer tokens to HLS',()async{
    String? cache;
    final paths=<String>[];
    var active=true;
    final client=MockClient((r)async{
      expect(r.url.origin,'https://api.sorani.cc');
      expect(r.followRedirects,isFalse);
      paths.add(r.url.path);
      http.Response reply(Map data)=>http.Response.bytes(utf8.encode(jsonEncode({'code':200,'data':data})),200);
      switch(r.url.path.split('/').last) {
        case 'play':
          expect(r.url.queryParameters['lineCode'],'anime_jp_m3u8');
          if (r.headers['Authorization']!='Bearer new-session')return reply({'canPlay':false,'message':'请登录'});
          return reply({'canPlay':true,'playUrl':'https://media.example/e.m3u8'});
        case 'refresh':
          expect(r.headers['Authorization'],'Bearer renewal');
          return reply({'token':'new-session','refreshToken':'renewal2'});
        case 'logout':return reply({});
        default: throw StateError('unexpected');
      }
    });
    final account=SoraniAccount('owner','source',()async=>active,
      transport:client,read:()async=>cache,write:(value)async{cache=value;});
    await expectLater(account.play('17'),throwsFormatException);
    expect(paths.length,1);
    cache=jsonEncode({'token':'old-session','refreshToken':'renewal'});
    final link=await account.play('17');
    expect(link.format, MediaStreamFormat.hls);
    expect(link.headers,{'Referer':'https://www.sorani.net/'});
    expect(paths.length,4);
    await account.logout();
    expect(cache,isNull);
    active=false;
    await expectLater(account.play('17'),throwsFormatException);
    expect(paths.length,5);
  });

  test('Declines redirect, private and denied playback, no arbitrary account endpoint',() async {
    for (final data in [
      {'canPlay':false,'playUrl':'https://media.example/e.mp4'},
      {'playUrl':'https://127.0.0.1/private'}, {'playUrl':'http://media.example/e.mp4'},
      {'playUrl':'file:///tmp/file'},
      {'playUrl':'https://user:pass@media.example/e.mp4'},
      {'redirect':true},
    ]) {
      final api=SoraniAccount('owner','x',()async=>true,read:()async=>null,
        transport:MockClient((r)async=>data.containsKey('redirect')?
          http.Response('',302,headers:{'Location':'https://unrelated.example'}):
          http.Response(jsonEncode({'code':200,'data':data}),200)));
      await expectLater(api.play('8'),throwsFormatException);
    }
  });

  testWidgets('Sorani entry offers manual verification, never submits empty credentials', (tester)async{
    var calls=0;
    final api=SoraniAccount('owner','x',()async=>true,read:()async=>null,
      transport:MockClient((r)async{calls++;return http.Response('{}',400);}));
    await tester.pumpWidget(MaterialApp(home:SoraniPage(api)));
    await tester.pumpAndSettle();
    expect(find.text('登录青空'),findsOneWidget);
    await tester.tap(find.text('下一步 · 拼图验证'));
    await tester.pump();
    expect(find.text('请输入青空账号和密码'),findsOneWidget);
    expect(calls,0);
    await tester.pumpWidget(const SizedBox());
  });
}
