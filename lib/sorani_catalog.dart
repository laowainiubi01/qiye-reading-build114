import 'package:flutter/material.dart';

const soraniGenres = <String>['奇幻','搞笑','战斗','校园','冒险','恋爱','科幻','治愈','热血','百合','后宫','悬疑','励志','青春','轻小说','剧情','机战','异世界','萝莉','竞技','神魔','泡面番','运动','魔法','战争','女性向','日常','肉番','推理','歌舞','犯罪','社会','恐怖','职场','美少女','游戏','历史','耽美','欢乐向','血腥','吸血鬼','伪娘','惊悚'];
const _sorts = {'latest':'最新','trending':'热门','rating':'好评'};
const _status = {'':'全部状态','0':'连载中','1':'已完结','3':'即将播出'};

class SoraniSelection {
  final String sort, category, genre, year, initial, status;
  const SoraniSelection({this.sort='latest',this.category='',this.genre='',
    this.year='',this.initial='',this.status=''});
  String get id => ['sorani',sort,category,genre,year,initial,status].join(':');
  String label(Map<String,String> categories) => [
    if(category.isNotEmpty) categories[category] ?? '',
    if(genre.isNotEmpty) genre,
    if(year.isNotEmpty) _yearNames[year] ?? year,
    if(initial.isNotEmpty) initial,
    if(status.isNotEmpty) _status[status] ?? '',
    _sorts[sort] ?? '最新',
  ].join(' · ');
}

const _yearNames = <String,String>{'1990s':'90年代','1980s':'80年代','1970s':'70年代','before-1970':'更早'};

Future<SoraniSelection?> chooseSoraniFilters(BuildContext context, Map<String,String> categories) {
  var sort='latest', category='', genre='', year='', initial='', status='';
  final years={'':'全部年份', for(var y=DateTime.now().year;y>=2000;y--) '$y':'$y',..._yearNames};
  final initials={'':'全部首字母','0-9':'0-9', for(final c in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ'.split('')) c:c};
  return showModalBottomSheet<SoraniSelection>(context:context, useSafeArea:true,
    isScrollControlled:true,showDragHandle:true,builder:(ctx)=>StatefulBuilder(
      builder:(ctx,refresh){
        Widget choices(String name, Map<String,String> options,String value,ValueChanged<String> select)=>
          Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(name,style:Theme.of(ctx).textTheme.titleSmall),
            const SizedBox(height:6),
            Wrap(spacing:6,runSpacing:4,children:[
              for(final item in options.entries)
                ChoiceChip(visualDensity:VisualDensity.compact,showCheckmark:false,
                  label:Text(item.value),selected:item.key==value,
                  onSelected:(_)=>refresh(()=>select(item.key))),
            ]),const SizedBox(height:12),
          ]);
        Widget menu(String name, Map<String,String> options, String value,ValueChanged<String> select)=>
          Expanded(child:DropdownButton<String>(value:value,isExpanded:true,
            borderRadius:BorderRadius.circular(12),menuMaxHeight:320,
            items:[for(final item in options.entries)
              DropdownMenuItem(value:item.key,child:Text(item.value,overflow:TextOverflow.ellipsis))],
            onChanged:(v){if(v!=null)refresh(()=>select(v));},hint:Text(name)));
        return SafeArea(top:false,child:SizedBox(height:MediaQuery.sizeOf(ctx).height*.78,
          child:Column(children:[
            Padding(padding:const EdgeInsets.fromLTRB(18,0,12,10),child:Row(children:[
              Expanded(child:Text('青空筛选',style:Theme.of(ctx).textTheme.titleLarge)),
              TextButton(onPressed:()=>refresh((){
                sort='latest';category=genre=year=initial=status='';
              }),child:const Text('重置')),
            ])),
            Expanded(child:ListView(padding:const EdgeInsets.symmetric(horizontal:18),children:[
              choices('排序',_sorts,sort,(v)=>sort=v),
              choices('分类',{'':'全部',...categories},category,(v)=>category=v),
              Row(children:[
                menu('年份',years,year,(v)=>year=v),const SizedBox(width:8),
                menu('首字母',initials,initial,(v)=>initial=v),const SizedBox(width:8),
                menu('状态',_status,status,(v)=>status=v),
              ]),
              const SizedBox(height:12),
              choices('题材',{'':'不限',for(final tag in soraniGenres) tag:tag},genre,(v)=>genre=v),
            ])),
            Padding(padding:const EdgeInsets.symmetric(horizontal:18,vertical:10),
              child:SizedBox(width:double.infinity,child:FilledButton(
                onPressed:()=>Navigator.pop(ctx,SoraniSelection(sort:sort,category:category,
                  year:year,initial:initial,status:status,genre:genre)),
                child:const Text('查看作品')))),
          ])));
      }));
}
