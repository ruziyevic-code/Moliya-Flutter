import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';

Future<void> main() async {
 WidgetsFlutterBinding.ensureInitialized();
 final prefs=await SharedPreferences.getInstance();
 GoogleFonts.config.allowRuntimeFetching=false;
 runApp(Moliya(prefs));
}
class Moliya extends StatefulWidget {
 final SharedPreferences prefs;
 const Moliya(this.prefs,{super.key});
 @override State<Moliya> createState()=>_MoliyaState();
}
class _MoliyaState extends State<Moliya>{
 List<Map<String,dynamic>> tx=[], goals=[];
 int page=0, period=2, theme=0;
 DateTime month=DateTime.now(); String? selected;
 final names=['Bosh sahifa','Tarix','Statistika','Maqsadlar','Sozlamalar'];
 final icons=[Icons.home_outlined,Icons.receipt_long_outlined,Icons.bar_chart_rounded,Icons.flag_outlined,Icons.settings_outlined];
 final green=const Color(0xff36b879), red=const Color(0xffe76b73);
 String day(DateTime d)=>DateFormat('yyyy-MM-dd').format(d);
 String money(num n)=>'${NumberFormat.decimalPattern('en_US').format(n).replaceAll(',', ' ')} so‘m';
 @override void initState(){super.initState();try{
 final raw=widget.prefs.getString('data');
 if(raw!=null){final d=jsonDecode(raw);tx=List<Map<String,dynamic>>.from(d['tx']);goals=List<Map<String,dynamic>>.from(d['goals']);theme=d['theme']??0;}
 else {goals=[{'name':'Asosiy maqsad','target':1000000,'saved':0}];}
 }catch(_){ } }
 void save(){widget.prefs.setString('data',jsonEncode({'tx':tx,'goals':goals,'theme':theme}));}
 void change(VoidCallback f){setState(f);save();}
 num sum(List<Map<String,dynamic>> a,String type)=>a.where((t)=>t['type']==type).fold<num>(0,(v,t)=>v+(t['amount'] as num));
 List<Map<String,dynamic>> get filtered{
 final n=DateTime.now();final today=DateTime(n.year,n.month,n.day);
 final start=[today,today.subtract(Duration(days:today.weekday-1)),DateTime(n.year,n.month),DateTime(n.year)][period];
 return tx.where((t)=>t['date'].compareTo(day(start))>=0&&t['date'].compareTo(day(today))<=0).toList();
 }
 String emoji(String s){s=s.toLowerCase();if(s.contains('ish')||s.contains('maosh'))return '💼';if(s.contains('ovqat'))return '🛒';if(s.contains('transport'))return '🚕';if(s.contains('noutbuk')||s.contains('kompyuter'))return '💻';if(s.contains('telefon'))return '📱';if(s.contains('ta’lim')||s.contains('kitob'))return '📚';if(s.contains('uy'))return '🏠';return '💰';}
 @override Widget build(BuildContext context){
 final seed=theme==2?Colors.cyan:const Color(0xff36b879);
 final base=ThemeData(useMaterial3:true,colorScheme:ColorScheme.fromSeed(seedColor:seed,brightness:theme==1?Brightness.light:Brightness.dark));
 return MaterialApp(debugShowCheckedModeBanner:false,title:'Moliya',theme:base.copyWith(textTheme:GoogleFonts.poppinsTextTheme(base.textTheme)),home:Builder(builder:(c)=>Scaffold(
 appBar:AppBar(title:Text(names[page],style:const TextStyle(fontWeight:FontWeight.w600)),actions:[if(page==0) IconButton(onPressed:()=>editTx(c),icon:const Icon(Icons.add_circle_outline))]),
 body:SafeArea(child:AnimatedSwitcher(duration:const Duration(milliseconds:220),child:ListView(key:ValueKey(page),padding:const EdgeInsets.all(16),children:content(c)))),
 bottomNavigationBar:NavigationBar(selectedIndex:page,onDestinationSelected:(i)=>setState(()=>page=i),destinations:List.generate(5,(i)=>NavigationDestination(icon:Icon(icons[i]),label:['Asosiy','Tarix','Statistika','Maqsad','Sozlama'][i]))),
 )));
 }
 Widget panel(Widget child)=>Card(elevation:0,margin:const EdgeInsets.only(bottom:14),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(22)),child:Padding(padding:const EdgeInsets.all(18),child:child));
 Widget heading(String s)=>Padding(padding:const EdgeInsets.only(bottom:12,top:6),child:Text(s,style:const TextStyle(fontSize:18,fontWeight:FontWeight.w600)));
 Widget tabs()=>Padding(padding:const EdgeInsets.only(bottom:16),child:Wrap(spacing:6,children:List.generate(4,(i)=>ChoiceChip(label:Text(['Bugun','Hafta','Oy','Yil'][i]),selected:period==i,onSelected:(_)=>setState(()=>period=i)))));
 Widget metric(String label,num n,Color color)=>Expanded(child:panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label),const SizedBox(height:8),Text(money(n),style:TextStyle(color:color,fontSize:16,fontWeight:FontWeight.w600))])));
 List<Widget> content(BuildContext c){
 final a=filtered,inc=sum(a,'in'),out=sum(a,'out');
 if(page==0)return [Container(padding:const EdgeInsets.all(24),margin:const EdgeInsets.only(bottom:18),decoration:BoxDecoration(borderRadius:BorderRadius.circular(28),gradient:const LinearGradient(colors:[Color(0xffb8efc5),Color(0xff77cfa1)])),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('Umumiy balans',style:TextStyle(color:Colors.black87)),const SizedBox(height:12),Text(money(sum(tx,'in')-sum(tx,'out')),style:const TextStyle(fontSize:29,fontWeight:FontWeight.w700,color:Color(0xff123d2a))),const Text('Barcha operatsiyalar',style:TextStyle(color:Colors.black54))])),FilledButton.icon(onPressed:()=>editTx(c),icon:const Icon(Icons.add),label:const Text('Operatsiya qo‘shish')),heading('Hisobot'),tabs(),Row(children:[metric('↗ Daromad',inc,green),const SizedBox(width:8),metric('↘ Xarajat',out,red)]),heading('So‘nggi operatsiyalar'),...entries(c,tx.reversed.take(5).toList())];
 if(page==1)return [panel(Column(children:[Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[IconButton(onPressed:()=>setState(()=>month=DateTime(month.year,month.month-1)),icon:const Icon(Icons.chevron_left)),Text('${month.year} / ${month.month}'),IconButton(onPressed:()=>setState(()=>month=DateTime(month.year,month.month+1)),icon:const Icon(Icons.chevron_right))]),GridView.count(crossAxisCount:7,shrinkWrap:true,physics:const NeverScrollableScrollPhysics(),children:[...['Du','Se','Ch','Pa','Ju','Sh','Ya'].map((x)=>Center(child:Text(x))),...List.generate(DateTime(month.year,month.month,1).weekday-1,(_)=>const SizedBox()),...List.generate(DateTime(month.year,month.month+1,0).day,(i){final d=day(DateTime(month.year,month.month,i+1));return InkWell(onTap:()=>setState(()=>selected=d),child:Container(decoration:BoxDecoration(color:selected==d?green:null,borderRadius:BorderRadius.circular(12)),child:Column(mainAxisAlignment:MainAxisAlignment.center,children:[Text('${i+1}'),if(tx.any((t)=>t['date']==d))const Icon(Icons.circle,size:5)])));})])])),if(selected!=null)...[heading(selected!),...entries(c,tx.where((t)=>t['date']==selected).toList())],heading('Barcha operatsiyalar'),...entries(c,tx)];
 if(page==2){final cats=<String,num>{};for(final t in a.where((t)=>t['type']=='out')){final k=t['cat'] as String;cats[k]=(cats[k]??0)+(t['amount'] as num);}return [tabs(),Row(children:[metric('Daromad',inc,green),const SizedBox(width:8),metric('Xarajat',out,red)]),panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[heading('Sof natija'),Text(money(inc-out)),const SizedBox(height:12),LinearProgressIndicator(value:inc+out==0?0:(inc/(inc+out)).toDouble(),color:green,backgroundColor:red)])),heading('Xarajat toifalari'),if(cats.isEmpty)panel(const Text('Xarajatlar yo‘q')),...cats.entries.map((e)=>panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${emoji(e.key)}  ${e.key}'),Text(money(e.value)),const SizedBox(height:8),LinearProgressIndicator(value:(e.value/out).toDouble(),color:red)])))];}
 if(page==3)return [FilledButton.icon(onPressed:()=>newGoal(c),icon:const Icon(Icons.add),label:const Text('Yangi maqsad')),const Padding(padding:EdgeInsets.all(12),child:Text('Jamg‘arma asosiy balansdan alohida')), ...goals.map((g)=>panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Text(emoji(g['name']),style:const TextStyle(fontSize:28)),const SizedBox(width:10),Expanded(child:Text(g['name'])),IconButton(onPressed:()async{if(await confirm(c))change(()=>goals.remove(g));},icon:const Icon(Icons.delete_outline))]),Text(money(g['saved']),style:TextStyle(fontSize:23,color:green)),Text('Maqsad: ${money(g['target'])}'),const SizedBox(height:12),LinearProgressIndicator(value:(g['saved']/g['target']).clamp(0.0,1.0).toDouble()),Text('Qoldi: ${money((g['target']-g['saved']).clamp(0,g['target']))}'),Row(children:[Expanded(child:TextButton(onPressed:()=>goalAmount(c,g,1),child:const Text('+ Qo‘shish'))),Expanded(child:TextButton(onPressed:()=>goalAmount(c,g,-1),child:const Text('− Ayirish')))])])))];
 return [heading('🎨 Ko‘rinish'),panel(Wrap(spacing:8,children:List.generate(3,(i)=>ChoiceChip(label:Text(['🌙 Tungi','☀️ Yorug‘','🌊 Moviy'][i]),selected:theme==i,onSelected:(_)=>change(()=>theme=i))))),heading('🗂️ Ma’lumotlar'),panel(Column(children:[const Text('Ma’lumotlar qurilmada saqlanadi.'),TextButton(onPressed:()async{if(await confirm(c))change(()=>tx.clear());},child:Text('Tarixni tozalash',style:TextStyle(color:red)))]))];
 }
 List<Widget> entries(BuildContext c,List<Map<String,dynamic>> list){final a=[...list]..sort((x,y)=>y['date'].compareTo(x['date']));return a.isEmpty?[panel(const Center(child:Text('Hozircha operatsiyalar yo‘q')))]:a.map((t)=>panel(Row(children:[CircleAvatar(child:Text(emoji(t['cat']))),const SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(t['cat'],style:const TextStyle(fontWeight:FontWeight.w600)),Text(t['date'],style:const TextStyle(fontSize:11)),if((t['note']??'').isNotEmpty)Text(t['note'])])),Flexible(child:Text('${t['type']=='in'?'+':'−'}${money(t['amount'])}',textAlign:TextAlign.end,style:TextStyle(color:t['type']=='in'?green:red,fontWeight:FontWeight.w600))),PopupMenuButton<String>(onSelected:(v)async{if(v=='edit'){editTx(c,t);}else if(await confirm(c)){change(()=>tx.remove(t));}},itemBuilder:(_)=>const [PopupMenuItem(value:'edit',child:Text('Tahrirlash')),PopupMenuItem(value:'delete',child:Text('O‘chirish'))])]))).toList();}
 Future<bool> confirm(BuildContext c)async=>await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:const Text('O‘chirishni tasdiqlang'),content:const Text('Bu amalni qaytarib bo‘lmaydi.'),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:const Text('Bekor qilish')),FilledButton(onPressed:()=>Navigator.pop(d,true),child:const Text('O‘chirish'))]))??false;
 Future<void> editTx(BuildContext c,[Map<String,dynamic>? old])async{
 final amount=TextEditingController(text:old?['amount']?.toString()??''),cat=TextEditingController(text:old?['cat']??'Ish'),note=TextEditingController(text:old?['note']??'');String type=old?['type']??'in';DateTime date=DateTime.tryParse(old?['date']??'')??DateTime.now();
 await showModalBottomSheet(context:c,isScrollControlled:true,builder:(d)=>StatefulBuilder(builder:(d,local)=>Padding(padding:EdgeInsets.fromLTRB(20,20,20,MediaQuery.of(d).viewInsets.bottom+24),child:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[heading(old==null?'Operatsiya qo‘shish':'Tahrirlash'),SegmentedButton<String>(segments:const [ButtonSegment(value:'in',label:Text('Daromad')),ButtonSegment(value:'out',label:Text('Xarajat'))],selected:{type},onSelectionChanged:(v)=>local(()=>type=v.first)),field(amount,'Summa',numeric:true),field(cat,'Toifa'),field(note,'Izoh'),TextButton.icon(onPressed:()async{final picked=await showDatePicker(context:d,initialDate:date,firstDate:DateTime(2000),lastDate:DateTime(2100));if(picked!=null)local(()=>date=picked);},icon:const Icon(Icons.calendar_today),label:Text(day(date))),FilledButton(onPressed:(){final n=int.tryParse(amount.text);if(n==null||n<=0||cat.text.trim().isEmpty)return;change((){if(old!=null)tx.remove(old);tx.add({'type':type,'amount':n,'cat':cat.text.trim(),'note':note.text,'date':day(date)});});Navigator.pop(d);},child:const Text('Saqlash'))])))));
 amount.dispose();cat.dispose();note.dispose();
 }
 Widget field(TextEditingController t,String label,{bool numeric=false})=>Padding(padding:const EdgeInsets.symmetric(vertical:7),child:TextField(controller:t,keyboardType:numeric?TextInputType.number:TextInputType.text,decoration:InputDecoration(labelText:label,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14)))));
 Future<void> newGoal(BuildContext c)async{final name=TextEditingController(),target=TextEditingController(),saved=TextEditingController(text:'0');await showDialog(context:c,builder:(d)=>AlertDialog(title:const Text('Yangi maqsad'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[field(name,'Nomi'),field(target,'Kerakli summa',numeric:true),field(saved,'Yig‘ilgan summa',numeric:true)])),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('Bekor qilish')),FilledButton(onPressed:(){final t=int.tryParse(target.text),s=int.tryParse(saved.text);if(t==null||t<=0||s==null||s<0||name.text.trim().isEmpty)return;change(()=>goals.add({'name':name.text.trim(),'target':t,'saved':s}));Navigator.pop(d);},child:const Text('Saqlash'))]));name.dispose();target.dispose();saved.dispose();}
 Future<void> goalAmount(BuildContext c,Map<String,dynamic> g,int sign)async{final a=TextEditingController();await showDialog(context:c,builder:(d)=>AlertDialog(title:Text(sign==1?'Pul qo‘shish':'Pul ayirish'),content:field(a,'Summa',numeric:true),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('Bekor qilish')),FilledButton(onPressed:(){final n=int.tryParse(a.text);if(n==null||n<=0||g['saved']+sign*n<0)return;change(()=>g['saved']+=sign*n);Navigator.pop(d);},child:const Text('Saqlash'))]));a.dispose();}
}
