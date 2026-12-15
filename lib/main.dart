import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:just_audio/just_audio.dart';
import 'package:share_plus/share_plus.dart';

const green=Color(0xff269e72);
const cats=['Barchasi','Podcast','Ingliz tili','IT','Biznes','Rivojlanish','Boshqa'];
const emojis=['📚','🎙️','🌍','💻','💼','🌱','📁'];
Widget categoryEmoji(int i,{double size=26})=>Image.asset('assets/emoji/$i.png',width:size,height:size,fit:BoxFit.contain,errorBuilder:(_,__,___)=>Text(emojis[i],style:TextStyle(fontSize:size)));
Widget brandMark({double size=34})=>Image.asset('assets/brand/logo.png',width:size,height:size);
String clock(int s)=>'${s~/60}:${(s%60).toString().padLeft(2,'0')}';
String sizeText(int n)=>n>=1073741824?'${(n/1073741824).toStringAsFixed(1)} GB':'${(n/1048576).toStringAsFixed(1)} MB';
class Media {
  String id,name,path,cat,note; bool video,fav,finished; int size,pos,duration,watched,lastOpened;
  Media({required this.id,required this.name,required this.path,required this.cat,required this.video,required this.size,this.fav=false,this.pos=0,this.duration=0,this.watched=0,this.note='',this.finished=false,this.lastOpened=0});
  factory Media.from(Map m)=>Media(id:m['id'],name:m['name'],path:m['path'],cat:m['cat'],video:m['video'],size:m['size'],fav:m['fav']??false,pos:m['pos']??0,duration:m['duration']??0,watched:m['watched']??0,note:m['note']??'',finished:m['finished']??((m['duration']??0)>0&&(m['pos']??0)>=(m['duration']??0)-2),lastOpened:m['lastOpened']??0);
  Map<String,dynamic> toJson()=>{'id':id,'name':name,'path':path,'cat':cat,'video':video,'size':size,'fav':fav,'pos':pos,'duration':duration,'watched':watched,'note':note,'finished':finished,'lastOpened':lastOpened};
}
Future<void> main() async {WidgetsFlutterBinding.ensureInitialized();runApp(FocusApp(await SharedPreferences.getInstance()));}
class FocusApp extends StatefulWidget {
 final SharedPreferences prefs; const FocusApp(this.prefs,{super.key});
 @override State<FocusApp> createState()=>_FocusAppState();
}
class _FocusAppState extends State<FocusApp>{
 late bool dark=widget.prefs.getBool('dark')??true;
 @override Widget build(BuildContext context)=>MaterialApp(debugShowCheckedModeBanner:false,title:'FocusTube',theme:ThemeData(useMaterial3:true,colorScheme:ColorScheme.fromSeed(seedColor:green,brightness:Brightness.light),scaffoldBackgroundColor:const Color(0xfff4f5f6)),darkTheme:ThemeData(useMaterial3:true,colorScheme:ColorScheme.fromSeed(seedColor:green,brightness:Brightness.dark),scaffoldBackgroundColor:const Color(0xff111315)),themeMode:dark?ThemeMode.dark:ThemeMode.light,home:Home(widget.prefs,dark,(v){setState(()=>dark=v);widget.prefs.setBool('dark',v);}));
}
class Home extends StatefulWidget{
 final SharedPreferences prefs; final bool dark; final ValueChanged<bool> theme;
 const Home(this.prefs,this.dark,this.theme,{super.key});
 @override State<Home> createState()=>_HomeState();
}
class _HomeState extends State<Home>{
 List<Media> items=[]; int tab=0,filter=0,sort=0,statusFilter=0; String query=''; bool busy=false; double progress=0;
 final TextEditingController search=TextEditingController();
 Color get surface=>widget.dark?const Color(0xff1d2023):Colors.white;
 @override void initState(){super.initState();try{items=(jsonDecode(widget.prefs.getString('library')??'[]') as List).map((m)=>Media.from(m as Map)).toList();}catch(_){}}
 @override void dispose(){search.dispose();super.dispose();}
 Future<void> save() async{await widget.prefs.setString('library',jsonEncode(items.map((e)=>e.toJson()).toList()));}
 void toast(String t){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(t),behavior:SnackBarBehavior.floating));}
 Widget tile(Widget child,{EdgeInsets padding=const EdgeInsets.all(16)})=>Container(padding:padding,decoration:BoxDecoration(color:surface,borderRadius:BorderRadius.circular(24)),child:child);
 Future<String?> category(String initial) async=>showModalBottomSheet<String>(context:context,showDragHandle:true,builder:(c)=>SafeArea(child:ListView(shrinkWrap:true,padding:const EdgeInsets.fromLTRB(16,0,16,16),children:[const Text('Kategoriya',style:TextStyle(fontSize:22,fontWeight:FontWeight.w700)),for(int i=1;i<cats.length;i++)ListTile(leading:categoryEmoji(i),title:Text(cats[i]),trailing:initial==cats[i]?const Icon(CupertinoIcons.check_mark_circled_solid,color:green):null,onTap:()=>Navigator.pop(c,cats[i]))])));
 Future<void> add() async{
 if(busy)return;HapticFeedback.selectionClick();setState(()=>busy=true);
 try{
 final selected=await FilePicker.platform.pickFiles(allowMultiple:true,type:FileType.custom,allowedExtensions:['mp4','m4v','mkv','webm','mov','mp3','m4a','aac','wav','ogg','flac']);
 if(selected==null||!mounted)return;
 final cat=await category('Podcast');if(cat==null||!mounted)return;
 setState((){busy=true;progress=0;});
 final root=await getApplicationDocumentsDirectory();final folder=Directory('${root.path}/media');await folder.create(recursive:true);
 int added=0,failed=0,processed=0;
 for(final f in selected.files){
 if(f.path==null){failed++;processed++;continue;}
 final id='${DateTime.now().microsecondsSinceEpoch}_$added';final ext=(f.extension??'').toLowerCase();final path='${folder.path}/$id.$ext';
 try{final input=File(f.path!);await input.copy(path);final media=Media(id:id,name:f.name.replaceFirst(RegExp(r'\.[^.]+$'),''),path:path,cat:cat,video:['mp4','m4v','mkv','webm','mov'].contains(ext),size:await File(path).length());items.insert(0,media);try{await save();}catch(_){items.remove(media);rethrow;}added++;}catch(_){failed++;try{await File(path).delete();}catch(_){}}
 processed++;if(mounted)setState(()=>progress=(processed/selected.files.length).clamp(0.0,1.0).toDouble());
 }
 toast('$added ta fayl qo‘shildi. $failed ta xato. Asl fayllar saqlandi.');
 }catch(_){toast('Faylni import qilib bo‘lmadi. Xotirani tekshiring.');}finally{if(mounted)setState(()=>busy=false);}
 }
 Future<void> open(Media m)async{
 if(busy)return;
 if(!await File(m.path).exists()){toast('Fayl topilmadi');return;}
 if(!mounted)return;
 m.lastOpened=DateTime.now().millisecondsSinceEpoch;await save();if(!mounted)return;
 await Navigator.of(context).push(PageRouteBuilder(pageBuilder:(_,__,___)=>Player(m,save),transitionsBuilder:(_,a,__,child)=>FadeTransition(opacity:a,child:SlideTransition(position:Tween(begin:const Offset(0,.04),end:Offset.zero).animate(CurvedAnimation(parent:a,curve:Curves.easeOutCubic)),child:child))));
 await save();if(mounted)setState((){});
 }
 Future<void> editNote(Media m)async{
 String draft=m.note;
 final value=await showDialog<String>(context:context,builder:(c)=>AlertDialog(title:const Text('Shaxsiy eslatma'),content:TextFormField(initialValue:m.note,maxLines:5,maxLength:2000,onChanged:(v)=>draft=v,decoration:const InputDecoration(hintText:'Muhim fikrlar...')),actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Bekor')),FilledButton(onPressed:()=>Navigator.pop(c,draft.trim()),child:const Text('Saqlash'))]));
 if(value!=null&&mounted){setState(()=>m.note=value);await save();}
 }
 Future<void> exportMedia(Media m)async{
 try{if(!await File(m.path).exists()){toast('Fayl topilmadi');return;}await Share.shareXFiles([XFile(m.path)],text:m.name);}catch(_){toast('Faylni ulashib bo‘lmadi');}
 }
 Future<void> menu(Media m)async{
 if(busy)return;
 final action=await showModalBottomSheet<String>(context:context,showDragHandle:true,builder:(c)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[ListTile(title:Text(m.name,maxLines:2,overflow:TextOverflow.ellipsis)),ListTile(leading:const Icon(CupertinoIcons.pencil),title:const Text('Nomini o‘zgartirish'),onTap:()=>Navigator.pop(c,'rename')),ListTile(leading:const Icon(CupertinoIcons.folder),title:const Text('Kategoriya'),onTap:()=>Navigator.pop(c,'cat')),ListTile(leading:const Icon(CupertinoIcons.doc_text),title:const Text('Shaxsiy eslatma'),onTap:()=>Navigator.pop(c,'note')),ListTile(leading:const Icon(CupertinoIcons.check_mark_circled),title:Text(m.finished?'Yakunlanmagan qilish':'Yakunlangan deb belgilash'),onTap:()=>Navigator.pop(c,'done')),ListTile(leading:const Icon(CupertinoIcons.share),title:const Text('Faylni ulashish / eksport'),onTap:()=>Navigator.pop(c,'export')),ListTile(leading:const Icon(CupertinoIcons.trash,color:Colors.redAccent),title:const Text('Kutubxonadan o‘chirish'),onTap:()=>Navigator.pop(c,'delete'))])));
 if(!mounted)return;
 if(action=='note'){await editNote(m);return;}
 if(action=='export'){await exportMedia(m);return;}
 if(action=='done'){m.finished=!m.finished;}
 if(action=='cat'){final c=await category(m.cat);if(c!=null)m.cat=c;}
 if(action=='rename'){final controller=TextEditingController(text:m.name);final name=await showDialog<String>(context:context,builder:(c)=>AlertDialog(title:const Text('Yangi nom'),content:TextField(controller:controller,autofocus:true),actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Bekor')),TextButton(onPressed:()=>Navigator.pop(c,controller.text.trim()),child:const Text('Saqlash'))]));if(name!=null&&name.isNotEmpty)m.name=name;controller.dispose();}
 if(action=='delete'){final yes=await showDialog<bool>(context:context,builder:(c)=>AlertDialog(title:const Text('Fayl o‘chirilsinmi?'),content:const Text('Faqat FocusTube ichidagi nusxa o‘chiriladi.'),actions:[TextButton(onPressed:()=>Navigator.pop(c,false),child:const Text('Bekor')),TextButton(onPressed:()=>Navigator.pop(c,true),child:const Text('O‘chirish'))]));if(yes==true){try{final f=File(m.path);if(await f.exists())await f.delete();items.remove(m);}catch(_){toast('O‘chirib bo‘lmadi');}}}
 await save();if(mounted)setState((){});
 }
 Widget mediaRow(Media m)=>tile(Row(children:[
 GestureDetector(onTap:()=>open(m),child:Container(width:68,height:68,decoration:BoxDecoration(color:green.withValues(alpha:.12),borderRadius:BorderRadius.circular(18)),child:Icon(m.video?CupertinoIcons.play_rectangle_fill:CupertinoIcons.headphones,size:30,color:green))),
 const SizedBox(width:12),Expanded(child:InkWell(onTap:()=>open(m),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(m.name,maxLines:2,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:15,fontWeight:FontWeight.w700)),const SizedBox(height:5),Text('${m.finished?'✓  ':''}${m.cat} · ${sizeText(m.size)}',style:TextStyle(fontSize:12,color:Theme.of(context).hintColor)),if(m.duration>0)...[const SizedBox(height:9),LinearProgressIndicator(value:(m.pos/m.duration).clamp(0.0,1.0).toDouble(),borderRadius:BorderRadius.circular(6),minHeight:4,color:green)]]))),
 IconButton(visualDensity:VisualDensity.compact,onPressed:(){setState(()=>m.fav=!m.fav);save();},icon:Icon(m.fav?CupertinoIcons.heart_fill:CupertinoIcons.heart,color:m.fav?green:null)),IconButton(visualDensity:VisualDensity.compact,onPressed:()=>menu(m),icon:const Icon(CupertinoIcons.ellipsis_vertical,size:19))
 ]),padding:const EdgeInsets.all(12));
 Widget library(bool favorites){
 final list=items.where((m)=>(!favorites||m.fav)&&(filter==0||favorites||m.cat==cats[filter])&&(statusFilter==0||favorites||(statusFilter==1?!m.finished:m.finished))&&('${m.name} ${m.note}'.toLowerCase().contains(query.toLowerCase()))).toList();
 if(sort==1)list.sort((a,b)=>a.name.toLowerCase().compareTo(b.name.toLowerCase()));if(sort==2)list.sort((a,b)=>b.size.compareTo(a.size));if(sort==3)list.sort((a,b)=>b.lastOpened.compareTo(a.lastOpened));
 final resumed=items.where((m)=>!m.finished&&m.pos>0&&m.pos<m.duration).toList()..sort((a,b)=>b.lastOpened.compareTo(a.lastOpened));
 return ListView(padding:const EdgeInsets.fromLTRB(18,12,18,110),children:[
 if(!favorites)Container(padding:const EdgeInsets.all(23),decoration:BoxDecoration(gradient:const LinearGradient(colors:[Color(0xff145d43),Color(0xff269e72)]),borderRadius:BorderRadius.circular(27)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('●  SHAXSIY KUTUBXONA',style:TextStyle(color:Colors.white70,fontSize:11,letterSpacing:1.4)),const SizedBox(height:16),const Text('Bilim uchun\nvaqt ajrat.',style:TextStyle(color:Colors.white,fontSize:29,fontWeight:FontWeight.w800,height:1.13)),const SizedBox(height:12),Text('${items.length} ta fayl  ·  ${sizeText(items.fold<int>(0,(s,m)=>s+m.size))}',style:const TextStyle(color:Colors.white70)),if(resumed.isNotEmpty)...[const SizedBox(height:13),FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:Colors.white,foregroundColor:const Color(0xff145d43)),onPressed:()=>open(resumed.first),icon:const Icon(CupertinoIcons.play_fill,size:17),label:const Text('Davom etish'))]])),
 const SizedBox(height:20),TextField(controller:search,onChanged:(v)=>setState(()=>query=v),decoration:InputDecoration(hintText:'Fayllarni qidirish',prefixIcon:const Icon(CupertinoIcons.search),filled:true,fillColor:surface,border:OutlineInputBorder(borderRadius:BorderRadius.circular(18),borderSide:BorderSide.none))),
 if(!favorites)...[const SizedBox(height:15),SizedBox(height:46,child:ListView.separated(scrollDirection:Axis.horizontal,itemCount:cats.length,separatorBuilder:(_,__)=>const SizedBox(width:7),itemBuilder:(_,i)=>ChoiceChip(avatar:categoryEmoji(i,size:23),label:Text(cats[i]),selected:filter==i,onSelected:(_){HapticFeedback.selectionClick();setState(()=>filter=i);},showCheckmark:false,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(17)))))],
 const SizedBox(height:12),
 if(!favorites)Wrap(spacing:7,children:[for(int i=0;i<3;i++)ChoiceChip(label:Text(['Hammasi','Ko‘rilmagan','Yakunlangan'][i]),selected:statusFilter==i,onSelected:(_)=>setState(()=>statusFilter=i))]),
 Row(children:[Expanded(child:Text(favorites?'Sevimli fayllar':'Barcha fayllar',style:const TextStyle(fontSize:20,fontWeight:FontWeight.w700))),PopupMenuButton<int>(tooltip:'Saralash',initialValue:sort,onSelected:(i)=>setState(()=>sort=i),icon:const Icon(CupertinoIcons.arrow_up_arrow_down),itemBuilder:(_)=>[for(int i=0;i<4;i++)PopupMenuItem(value:i,child:Text(['Yangi qo‘shilgan','Nom bo‘yicha','Hajmi bo‘yicha','Oxirgi ochilgan'][i]))])]),const SizedBox(height:8),
 if(list.isEmpty)tile(Column(children:[const SizedBox(height:17),const Icon(CupertinoIcons.tray,size:52,color:green),const SizedBox(height:12),Text(favorites?'Sevimlilar hali yo‘q':'Fayllar topilmadi',style:const TextStyle(fontWeight:FontWeight.w700,fontSize:17)),const SizedBox(height:7),Text(favorites?'Yurak belgisini bosib saqlang.':'Video yoki audio fayl import qiling.',textAlign:TextAlign.center),const SizedBox(height:14),if(!favorites)FilledButton.icon(onPressed:busy?null:add,icon:const Icon(CupertinoIcons.add),label:const Text('Fayl qo‘shish'))])) else for(final m in list)...[mediaRow(m),const SizedBox(height:9)],
 ]);
 }
 Widget stats()=>ListView(padding:const EdgeInsets.fromLTRB(18,12,18,110),children:[tile(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('⏱  Jami tinglangan va ko‘rilgan'),const SizedBox(height:14),Text('${items.fold<int>(0,(s,m)=>s+m.watched)~/60} daqiqa',style:const TextStyle(fontSize:34,fontWeight:FontWeight.w800,color:green)),const SizedBox(height:12),Text('${items.where((m)=>m.finished).length} ta yakunlangan fayl')])),const SizedBox(height:14),tile(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('Kategoriyalar',style:TextStyle(fontSize:20,fontWeight:FontWeight.bold)),const SizedBox(height:12),for(int i=1;i<cats.length;i++)Padding(padding:const EdgeInsets.symmetric(vertical:9),child:Row(children:[categoryEmoji(i,size:24),const SizedBox(width:12),Expanded(child:Text(cats[i])),Text('${items.where((m)=>m.cat==cats[i]).length} ta',style:const TextStyle(fontWeight:FontWeight.w600))]))]))]);
 Future<void> settings()async=>showModalBottomSheet<void>(context:context,showDragHandle:true,builder:(c)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[const Text('Sozlamalar',style:TextStyle(fontSize:23,fontWeight:FontWeight.bold)),SwitchListTile(secondary:const Icon(CupertinoIcons.moon_stars),title:const Text('Qorong‘i rejim'),value:widget.dark,onChanged:(v){Navigator.pop(c);widget.theme(v);}),const ListTile(leading:Icon(CupertinoIcons.lock_shield),title:Text('Shaxsiy xotira'),subtitle:Text('Fayllar ilovaning ichki papkasida. Ilova o‘chirilsa, nusxalar ham o‘chadi.')),const ListTile(leading:Icon(CupertinoIcons.wifi_slash),title:Text('Offline · Bepul'),subtitle:Text('FocusTube 2.0'))])));
 @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(backgroundColor:Colors.transparent,title:Row(children:[if(tab==0)...[brandMark(),const SizedBox(width:10)],Text(['FocusTube','Sevimlilar','Statistika'][tab],style:const TextStyle(fontSize:27,fontWeight:FontWeight.w800,letterSpacing:-.8))]),actions:[IconButton(onPressed:settings,icon:const Icon(CupertinoIcons.gear_alt)),const SizedBox(width:8)]),body:Stack(children:[AnimatedSwitcher(duration:const Duration(milliseconds:240),child:KeyedSubtree(key:ValueKey(tab),child:tab==2?stats():library(tab==1))),if(busy)Positioned(top:0,left:0,right:0,child:LinearProgressIndicator(value:progress,color:green))]),floatingActionButton:FloatingActionButton(backgroundColor:green,foregroundColor:Colors.white,onPressed:busy?null:add,child:const Icon(CupertinoIcons.add,size:29)),floatingActionButtonLocation:FloatingActionButtonLocation.centerDocked,bottomNavigationBar:BottomAppBar(color:surface,shape:const CircularNotchedRectangle(),notchMargin:8,height:77,child:Row(mainAxisAlignment:MainAxisAlignment.spaceAround,children:[nav(0,CupertinoIcons.square_stack,'Kutubxona'),nav(1,CupertinoIcons.heart,'Sevimli'),const SizedBox(width:52),nav(2,CupertinoIcons.chart_bar,'Statistika'),InkWell(onTap:settings,child:const Column(mainAxisAlignment:MainAxisAlignment.center,children:[Icon(CupertinoIcons.gear_alt,size:23),SizedBox(height:4),Text('Sozlama',style:TextStyle(fontSize:10))]))])));
 Widget nav(int i,IconData icon,String label)=>InkWell(borderRadius:BorderRadius.circular(16),onTap:(){HapticFeedback.selectionClick();setState((){tab=i;query='';search.clear();});},child:Column(mainAxisAlignment:MainAxisAlignment.center,children:[Icon(icon,color:tab==i?green:null,size:24),const SizedBox(height:4),Text(label,style:TextStyle(fontSize:10,color:tab==i?green:null,fontWeight:tab==i?FontWeight.bold:FontWeight.normal))]));
}
class Player extends StatefulWidget{
 final Media media;final Future<void> Function() save;
 const Player(this.media,this.save,{super.key});
 @override State<Player> createState()=>_PlayerState();
}
class _PlayerState extends State<Player> with WidgetsBindingObserver{
 VideoPlayerController? v;AudioPlayer? a;Timer? timer;bool ready=false,failed=false;double speed=1;int last=0;bool saving=false;
 Media get m=>widget.media;
 int get position=>m.video?(v?.value.position.inSeconds??0):(a?.position.inSeconds??0);
 int get duration=>m.video?(v?.value.duration.inSeconds??0):(a?.duration?.inSeconds??0);
 bool get playing=>m.video?(v?.value.isPlaying??false):(a?.playing??false);
 @override void initState(){super.initState();WidgetsBinding.instance.addObserver(this);init();}
 Future<void> init()async{try{if(m.video){v=VideoPlayerController.file(File(m.path));await v!.initialize();await v!.seekTo(Duration(seconds:m.pos));}else{a=AudioPlayer();await a!.setFilePath(m.path);await a!.seek(Duration(seconds:m.pos));}if(!mounted)return;last=position;m.duration=duration;setState(()=>ready=true);timer=Timer.periodic(const Duration(seconds:1),(_){if(!mounted)return;final p=position;if(playing&&p>last&&p-last<=4)m.watched++;last=p;m.pos=p;m.duration=duration;if(duration>0&&p>=duration)m.finished=true;setState((){});if(!saving){saving=true;widget.save().whenComplete(()=>saving=false);}});}catch(_){if(mounted)setState(()=>failed=true);}}
 @override void didChangeAppLifecycleState(AppLifecycleState state){if(state==AppLifecycleState.paused||state==AppLifecycleState.inactive){v?.pause();a?.pause();if(ready){m.pos=position;widget.save();}}}
 Future<void> seek(int s)async{final target=Duration(seconds:s.clamp(0,duration).toInt());if(m.video){await v!.seekTo(target);}else{await a!.seek(target);}last=position;if(mounted)setState((){});}
 Future<void> toggle()async{if(playing){if(m.video){await v!.pause();}else{await a!.pause();}}else{if(position>=duration-1&&duration>0)await seek(0);if(m.video){await v!.play();}else{unawaited(a!.play().catchError((Object _){}));}}if(mounted)setState((){});}
 @override void dispose(){WidgetsBinding.instance.removeObserver(this);timer?.cancel();if(ready){m.pos=position;m.duration=duration;if(duration>0&&position>=duration)m.finished=true;widget.save();}v?.dispose();a?.dispose();super.dispose();}
 @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('Hozir ijroda'),actions:[IconButton(onPressed:(){setState(()=>m.fav=!m.fav);widget.save();},icon:Icon(m.fav?CupertinoIcons.heart_fill:CupertinoIcons.heart,color:green))]),body:SafeArea(child:failed?const Center(child:Text('Bu formatni ijro qilib bo‘lmadi.')):!ready?const Center(child:CircularProgressIndicator()):ListView(padding:const EdgeInsets.all(22),children:[ClipRRect(borderRadius:BorderRadius.circular(28),child:m.video?AspectRatio(aspectRatio:v!.value.aspectRatio,child:VideoPlayer(v!)):Container(height:280,decoration:const BoxDecoration(gradient:LinearGradient(colors:[Color(0xff145d43),green])),child:const Center(child:Icon(CupertinoIcons.headphones,color:Colors.white,size:110)))),const SizedBox(height:26),Text(m.name,style:const TextStyle(fontSize:26,fontWeight:FontWeight.w800)),const SizedBox(height:7),Text('${m.cat} · Offline'),const SizedBox(height:24),Slider(value:position.clamp(0,duration).toDouble(),max:duration>0?duration.toDouble():1,onChanged:(x)=>seek(x.round()),activeColor:green),Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Text(clock(position)),Text(clock(duration))]),const SizedBox(height:14),Row(mainAxisAlignment:MainAxisAlignment.spaceEvenly,children:[IconButton(iconSize:34,onPressed:()=>seek(position-15),icon:const Icon(CupertinoIcons.gobackward_15)),FloatingActionButton.large(backgroundColor:green,foregroundColor:Colors.white,onPressed:toggle,child:Icon(playing?CupertinoIcons.pause_fill:CupertinoIcons.play_fill,size:35)),IconButton(iconSize:34,onPressed:()=>seek(position+15),icon:const Icon(CupertinoIcons.goforward_15))]),const SizedBox(height:24),Center(child:PopupMenuButton<double>(initialValue:speed,onSelected:(s)async{if(m.video){await v!.setPlaybackSpeed(s);}else{await a!.setSpeed(s);}if(mounted)setState(()=>speed=s);},itemBuilder:(_)=>[for(final s in [.75,1.0,1.25,1.5,2.0])PopupMenuItem(value:s,child:Text('${s}x'))],child:Chip(label:Text('${speed}x  ·  Tezlik')))),if(m.video)TextButton.icon(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>Scaffold(backgroundColor:Colors.black,body:SafeArea(child:Stack(children:[Center(child:AspectRatio(aspectRatio:v!.value.aspectRatio,child:VideoPlayer(v!))),Positioned(top:8,left:8,child:IconButton(onPressed:()=>Navigator.pop(context),icon:const Icon(Icons.close,color:Colors.white)))]))))),icon:const Icon(CupertinoIcons.fullscreen),label:const Text('Katta ekran'))])));
}
