import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qread_plus/sorani_catalog.dart';

void main() {
  test('筛选条件可在目录分页时还原', () {
    const choice = SoraniSelection(sort:'rating',category:'1',genre:'奇幻',year:'2024',initial:'A',status:'0');
    expect(choice.id,'sorani:rating:1:奇幻:2024:A:0');
    expect(choice.label({'1':'TV番剧'}),'TV番剧 · 奇幻 · 2024 · A · 连载中 · 好评');
    expect(soraniGenres.toSet().length,43);
    expect(const SoraniSelection().id,'sorani:latest:::::');
  });
  testWidgets('青空可在小屏上选择组合分类和重置', (tester) async {
    tester.view.physicalSize = const Size(375,667);
    tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SoraniSelection? choice;
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:Builder(builder:(context)=>
        TextButton(onPressed:()async{
          choice=await chooseSoraniFilters(context,{'1':'TV番剧','2':'剧场动画','5':'特摄剧场','7':'国漫'});
        },child:const Text('筛选'))))));
    await tester.tap(find.text('筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('好评'));
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('TV番剧'));
    await tester.ensureVisible(find.text('奇幻'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('奇幻'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看作品'));
    await tester.pumpAndSettle();
    expect(choice?.id,'sorani:latest:1:奇幻:::');
    expect(tester.takeException(),isNull);
  });
}
