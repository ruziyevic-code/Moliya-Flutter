import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'dart:typed_data';
import 'package:excel/excel.dart' as xls;
import 'package:share_plus/share_plus.dart';
import 'package:local_auth/local_auth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, PlatformDispatcher;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';

void recordDiagnostic(SharedPreferences prefs,String source){
 try{final items=prefs.getStringList('diagnostic_events')??[];items.add(jsonEncode({'time':DateTime.now().toUtc().toIso8601String(),'source':source}));if(items.length>100)items.removeRange(0,items.length-100);prefs.setStringList('diagnostic_events',items);}catch(_){}
}

 // Each Firebase UID and the guest mode have separate on-device ledgers.
 // The old unscoped ledger is kept untouched until the user chooses its owner.
 class LedgerStorage {
  LedgerStorage(this.prefs);
  final SharedPreferences prefs;
  Future<void> _writes=Future<void>.value();
  String key(String? uid,String field)=>'ledger.v2.${uid==null?'guest':'uid.${base64Url.encode(utf8.encode(uid))}'}.$field';
  Map<String,dynamic>? read(String? uid){
   final raw=prefs.getString(key(uid,'data'));
   if(raw==null)return null;
   final data=Map<String,dynamic>.from(jsonDecode(raw) as Map);
   if(data['tx'] is! List||data['goals'] is! List)throw const FormatException('Invalid ledger');
   return data;
  }
  Future<void> write(String? uid,Map<String,dynamic> data){
   final k=key(uid,'data'),raw=jsonEncode(data);
   final next=_writes.then((_) async {if(!await prefs.setString(k,raw))throw StateError('Local persistence failed');});
   _writes=next.then<void>((_) {},onError:(Object _,StackTrace __){});
   return next;
  }
  bool get hasLegacy=>prefs.getString('data')!=null;
  Future<void> migrateLegacy(String? uid,List<String> codes) async {
   if(!hasLegacy)return;
   final existing=read(uid);
   if(existing!=null&&((existing['tx'] as List).isNotEmpty||(existing['goals'] as List).isNotEmpty))throw StateError('Destination is not empty');
   final data=Map<String,dynamic>.from(jsonDecode(prefs.getString('data')!) as Map);
   if(data['tx'] is! List||data['goals'] is! List)throw const FormatException('Invalid legacy ledger');
   List<Map<String,dynamic>>.from(data['tx']);List<Map<String,dynamic>>.from(data['goals']);
   data['currency']=prefs.getString('currency')??data['currency']??'UZS';
   if(!codes.contains(data['currency']))data['currency']='UZS';
   for(final field in ['custom_categories','hidden_categories']){
    final value=prefs.getStringList(field);
    if(value!=null&&!await prefs.setStringList(key(uid,field),value))throw StateError('Migration failed');
   }
   for(final code in codes){
    final field='monthly_limit_$code',value=prefs.getInt('monthly_limit_$code');
    if(value!=null&&!await prefs.setInt(key(uid,field),value))throw StateError('Migration failed');
   }
   await write(uid,data);
   // Keep the source until the destination has been written successfully.
   if(!await prefs.remove('data'))throw StateError('Migration cleanup failed');
  }
  Future<void> deleteScope(String uid) async {
   await _writes;
   final prefix=key(uid,'');
   for(final k in prefs.getKeys().where((k)=>k.startsWith(prefix)).toList()){
    if(!await prefs.remove(k))throw StateError('Account data deletion failed');
   }
  }
 }


class CloudConflict implements Exception {}
class LedgerMerge {
 static dynamic canonical(dynamic v){
  if(v is Map){final keys=v.keys.map((k)=>k.toString()).toList()..sort();return {for(final k in keys)k:canonical(v[k])};}
  if(v is List)return v.map(canonical).toList();
  return v;
 }
 static bool same(dynamic a,dynamic b)=>jsonEncode(canonical(a))==jsonEncode(canonical(b));
 static Map<String,dynamic> copy(Map<String,dynamic> data)=>Map<String,dynamic>.from(jsonDecode(jsonEncode(data)) as Map);
 static bool needsInitialRestore(Map<String,dynamic>? base,List<dynamic> transactions,List<dynamic> goals)=>base==null&&transactions.isEmpty&&goals.isEmpty;
 static Map<String,dynamic> empty()=>{'tx':[],'goals':[],'currency':'UZS','order':[0,1,2,3,4],'hidden':[],'customCategories':[],'hiddenCategories':[],'limits':<String,int>{}};
 static Map<String,dynamic> validate(dynamic value){
  final m=Map<String,dynamic>.from(value as Map);
  if(m['tx'] is! List||m['goals'] is! List||m['currency'] is! String)throw const FormatException('Incomplete ledger');
  final result=empty();
  for(final key in result.keys){if(m.containsKey(key))result[key]=m[key];}
  if(!['UZS','USD','RUB','EUR','KZT','GBP'].contains(result['currency']))throw const FormatException('Currency');
  for(final key in ['tx','goals']){
   final records=result[key];if(records is! List)throw const FormatException('Records');
   final seen=<String>{};
   for(final item in records){
    if(item is! Map||item['id'] is! String||(item['id'] as String).isEmpty||!seen.add(item['id'] as String))throw const FormatException('Record ID');
    if(key=='tx'){
     final amount=item['amount'];
     if(amount is! num||!amount.isFinite||amount<=0||!['in','out'].contains(item['type'])||item['cat'] is! String||item['date'] is! String||DateTime.tryParse(item['date'])==null||(item['note']!=null&&item['note'] is! String))throw const FormatException('Transaction');
    }else{
     final target=item['target'],saved=item['saved'];
     if(item['name'] is! String||target is! num||!target.isFinite||target<=0||saved is! num||!saved.isFinite||saved<0||(item['emoji']!=null&&item['emoji'] is! String))throw const FormatException('Goal');
    }
   }
  }
  for(final key in ['customCategories','hiddenCategories']){if(result[key] is! List||(result[key] as List).any((e)=>e is! String))throw const FormatException('Categories');}
  for(final key in ['order','hidden']){if(result[key] is! List||(result[key] as List).any((e)=>e is! int||e<0||e>4))throw const FormatException('Analysis settings');}
  if((result['order'] as List).toSet().length!=5||(result['order'] as List).length!=5)throw const FormatException('Analysis order');
  final limits=result['limits'];if(limits is! Map||limits.entries.any((e)=>!['UZS','USD','RUB','EUR','KZT','GBP'].contains(e.key)||e.value is! int||e.value<0))throw const FormatException('Limits');
  return copy(result);
 }
 static dynamic choose(dynamic base,dynamic local,dynamic remote,bool? preferLocal){
  if(same(local,remote))return local;
  if(same(local,base))return remote;
  if(same(remote,base))return local;
  if(preferLocal==null)throw CloudConflict();
  return preferLocal?local:remote;
 }
 static Map<String,dynamic> merge(Map<String,dynamic>? base,Map<String,dynamic> local,Map<String,dynamic>? remote,{bool? preferLocal}){
  local=validate(local);
  if(remote==null)return local;
  remote=validate(remote);
  if(same(local,remote))return local;
  if(base==null){
   if(same(local,empty()))return remote;
   if(same(remote,empty()))return local;
   if(preferLocal==null)throw CloudConflict();
   return preferLocal?local:remote;
  }
  base=validate(base);
  final result=<String,dynamic>{};
  for(final key in ['tx','goals']){
   Map<String,dynamic> byId(Map<String,dynamic> m)=>{for(final item in m[key] as List)item['id'] as String:item};
   final b=byId(base),l=byId(local),r=byId(remote);
   final ids={...r.keys,...l.keys,...b.keys};
   final items=<dynamic>[];
   for(final id in ids){final v=choose(b[id],l[id],r[id],preferLocal);if(v!=null)items.add(v);}
   result[key]=items;
  }
  for(final key in ['currency','order','hidden','customCategories','hiddenCategories','limits'])result[key]=choose(base[key],local[key],remote[key],preferLocal);
  // Never combine ledgers recorded in different currencies.
  if(local['currency']!=remote['currency']&&((local['tx'] as List).isNotEmpty||(local['goals'] as List).isNotEmpty||(remote['tx'] as List).isNotEmpty||(remote['goals'] as List).isNotEmpty)){
   if(preferLocal==null)throw CloudConflict();
   return preferLocal?local:remote;
  }
  return validate(result);
 }
}

bool moliyaEmojiLoaded=false;
Future<void> main() async {
 WidgetsFlutterBinding.ensureInitialized();
 try { await Firebase.initializeApp(options: const FirebaseOptions(apiKey:'AIzaSyA8k4pSNoAOdoA3i7xlfZOklQvvuL_MTu4',appId:'1:717523645312:android:ea4b52ec4349bbf8048765',messagingSenderId:'717523645312',projectId:'moliya-794b1')); FirebaseFirestore.instance.settings=const Settings(persistenceEnabled:false); } catch (_) {}
 final prefs=await SharedPreferences.getInstance();
 FlutterError.onError=(details){recordDiagnostic(prefs,'flutter');FlutterError.presentError(details);};
 PlatformDispatcher.instance.onError=(error,stack){recordDiagnostic(prefs,'async');return false;};
 GoogleFonts.config.allowRuntimeFetching=false;
 try{final loader=FontLoader('MoliyaEmoji')..addFont(rootBundle.load('assets/fonts/MoliyaEmoji.ttf'));await loader.load();moliyaEmojiLoaded=true;}catch(_){}
 runApp(Moliya(prefs));
}
class Moliya extends StatefulWidget {
 final SharedPreferences prefs;
 const Moliya(this.prefs,{super.key});
 @override State<Moliya> createState()=>_MoliyaState();
}
class _MoliyaState extends State<Moliya> with WidgetsBindingObserver{
 final secure=const FlutterSecureStorage(aOptions:AndroidOptions(encryptedSharedPreferences:true));
 final biometrics=LocalAuthentication();
 bool get biometricEnabled=>widget.prefs.getBool('biometric_enabled')??false;
 String? pin; bool pinReady=false,locked=true,pinBusy=false,autoPrompted=false; int failures=0; DateTime? retryAt; int pinErrorTick=0;
 bool pinLoadError=false;
 Future<void> loadPin()async{if(mounted)setState(()=>pinLoadError=false);try{final p=await secure.read(key:'app_pin');final retry=await secure.read(key:'pin_retry');final count=await secure.read(key:'pin_failures');if(!mounted)return;setState((){pin=p;retryAt=DateTime.tryParse(retry??'');failures=int.tryParse(count??'')??0;locked=p!=null;pinReady=true;});}catch(_){if(mounted)setState((){pinReady=false;pinLoadError=true;});}}
 final navKey=GlobalKey<NavigatorState>();
 final reminderMessengerKey=GlobalKey<ScaffoldMessengerState>();
 final backgroundClock=Stopwatch();
 int get lockMinutes=>widget.prefs.getInt('lock_minutes')??1;
 String lockLabel(int n)=>n==0?tr('Darhol','Immediately','Сразу'):n==60?tr('1 soatdan keyin','After 1 hour','Через 1 час'):tr('$n daqiqadan keyin','After $n min','Через $n мин');
 Future<void> chooseLockDelay(BuildContext c)async{final v=await showDialog<int>(context:c,builder:(d)=>SimpleDialog(title:Text(tr('Avtomatik qulflash','Auto lock','Автоблокировка')),children:[for(final n in [0,1,5,10,15,30,60]) RadioListTile<int>(value:n,groupValue:lockMinutes,title:Text(lockLabel(n)),onChanged:(v)=>Navigator.pop(d,v))]));if(v!=null&&mounted){await widget.prefs.setInt('lock_minutes',v);if(mounted)setState((){});}}
 @override void didChangeAppLifecycleState(AppLifecycleState state){
 if(state==AppLifecycleState.resumed){startCloudTimer();scheduleCloudSync();}
 if(state==AppLifecycleState.paused){cloudTimer?.cancel();cloudDebounce?.cancel();}
 if(state==AppLifecycleState.paused&&pin!=null&&!locked&&!pinBusy){backgroundClock..reset()..start();}
 if(state==AppLifecycleState.resumed&&backgroundClock.isRunning){backgroundClock.stop();if(pin!=null&&!locked&&backgroundClock.elapsed>=Duration(minutes:lockMinutes)&&mounted){navKey.currentState?.popUntil((r)=>r.isFirst);setState((){locked=true;autoPrompted=false;addOpen=false;});}backgroundClock.reset();}
 }
 @override void dispose(){cloudTimer?.cancel();cloudDebounce?.cancel();accountSubscription?.cancel();WidgetsBinding.instance.removeObserver(this);super.dispose();}
 Future<void> resetAttempts()async{await secure.delete(key:'pin_retry');await secure.delete(key:'pin_failures');failures=0;retryAt=null;}
 Future<bool> verifyPin(String value)async{if(retryAt!=null&&DateTime.now().isBefore(retryAt!))return false;if(value==pin){await resetAttempts();return true;}failures++;if(failures>=3){retryAt=DateTime.now().add(const Duration(seconds:30));await secure.write(key:'pin_retry',value:retryAt!.toIso8601String());failures=0;}await secure.write(key:'pin_failures',value:failures.toString());return false;}
 Future<bool> authenticateDevice({bool biometricOnly=true})async{try{return await biometrics.authenticate(localizedReason:tr('Shaxsingizni tasdiqlang','Verify your identity','Подтвердите личность'),options:AuthenticationOptions(biometricOnly:biometricOnly,stickyAuth:false));}catch(_){return false;}}
 Future<void> biometricUnlock(BuildContext c,{bool setup=false})async{if(pinBusy||pin==null)return;setState(()=>pinBusy=true);try{if(await authenticateDevice()&&mounted){if(setup){await widget.prefs.setBool('biometric_enabled',true);}else{await resetAttempts();if(mounted){if(c.mounted){final messenger=ScaffoldMessenger.maybeOf(c);messenger?.clearSnackBars();messenger?.removeCurrentSnackBar();}setState(()=>locked=false);}}}}finally{if(mounted)setState(()=>pinBusy=false);}}
 Future<String?> askPin(BuildContext c,String title,{int length=4})=>Navigator.of(c).push<String>(MaterialPageRoute(fullscreenDialog:true,builder:(d)=>Scaffold(appBar:AppBar(title:const Text('PIN-kod')),body:SafeArea(child:Center(child:SingleChildScrollView(padding:const EdgeInsets.all(24),child:_PinPad(title:title,length:length,onComplete:(v)=>Navigator.pop(d,v))))))));
 Future<bool> createPin(BuildContext c)async{final p=await askPin(c,tr('Yangi PIN yarating','Create new PIN','Создайте PIN'));if(p==null||!c.mounted)return false;final q=await askPin(c,tr('PINni tasdiqlang','Confirm PIN','Подтвердите PIN'));if(p!=q||!c.mounted)return false;await secure.write(key:'app_pin',value:p);await resetAttempts();if(mounted)setState(()=>pin=p);return true;}
 Future<void> disablePin(BuildContext c)async{if(pin==null||pinBusy)return;final old=await askPin(c,tr('Joriy PIN','Current PIN','Текущий PIN'),length:pin!.length);if(old==null||!c.mounted)return;final valid=await verifyPin(old);if(!c.mounted)return;if(!valid){final messenger=ScaffoldMessenger.maybeOf(c);messenger?.clearSnackBars();messenger?.removeCurrentSnackBar();messenger?.showSnackBar(SnackBar(backgroundColor:Colors.red.shade700,content:Text(retryAt!=null&&DateTime.now().isBefore(retryAt!)?tr('30 soniya kuting','Wait 30 seconds','Подождите 30 секунд'):tr('PIN noto‘g‘ri','Incorrect PIN','Неверный PIN'),style:const TextStyle(color:Colors.white))));return;}final confirm=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Kirish kodini faolsizlantirish','Disable passcode','Отключить код-пароль')),content:Text(tr('PIN va biometrik himoya o‘chiriladi.','PIN and biometric protection will be disabled.','PIN и биометрическая защита будут отключены.')),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Faolsizlantirish','Disable','Отключить'),style:const TextStyle(color:Colors.redAccent)))]));if(confirm!=true||!c.mounted)return;await secure.delete(key:'app_pin');await secure.delete(key:'recovery_code');await secure.delete(key:'recovery_uid');await widget.prefs.setBool('biometric_enabled',false);await resetAttempts();if(mounted)setState((){pin=null;locked=false;autoPrompted=false;});}
 Future<void> configurePin(BuildContext c)async{if(pin==null){await createPin(c);return;}final old=await askPin(c,tr('Joriy PIN','Current PIN','Текущий PIN'),length:pin!.length);if(old==null||!c.mounted)return;final valid=await verifyPin(old);if(!c.mounted)return;if(!valid){final messenger=ScaffoldMessenger.maybeOf(c);messenger?.clearSnackBars();messenger?.removeCurrentSnackBar();messenger?.showSnackBar(SnackBar(backgroundColor:Colors.red.shade700,content:Text(retryAt!=null&&DateTime.now().isBefore(retryAt!)?tr('30 soniya kuting','Wait 30 seconds','Подождите 30 секунд'):tr('PIN noto‘g‘ri','Incorrect PIN','Неверный PIN'),style:const TextStyle(color:Colors.white))));return;}final action=await showDialog<String>(context:c,builder:(d)=>SimpleDialog(children:[SimpleDialogOption(onPressed:()=>Navigator.pop(d,'change'),child:Text(tr('PINni o‘zgartirish','Change PIN','Изменить PIN'))),SimpleDialogOption(onPressed:()=>Navigator.pop(d,'remove'),child:Text(tr('PINni o‘chirish','Remove PIN','Удалить PIN'))),if(account!=null)SimpleDialogOption(onPressed:()=>Navigator.pop(d,'google'),child:Text(tr('Google orqali tiklashni bog‘lash','Link Google recovery','Привязать восстановление Google'))),SimpleDialogOption(onPressed:()=>Navigator.pop(d,'recovery'),child:Text(tr('Tiklash kodini yaratish','Create recovery code','Создать код восстановления')))]));if(!c.mounted)return;if(action=='change'){await createPin(c);}else if(action=='remove'){await secure.delete(key:'app_pin');await secure.delete(key:'recovery_code');await secure.delete(key:'recovery_uid');await widget.prefs.setBool('biometric_enabled',false);await resetAttempts();if(mounted)setState((){pin=null;locked=false;autoPrompted=false;});}else if(action=='google'){final u=FirebaseAuth.instance.currentUser;if(u!=null)await secure.write(key:'recovery_uid',value:u.uid);}else if(action=='recovery'){final random=math.Random.secure();final code=List.generate(16,(_)=>random.nextInt(10)).join();await secure.write(key:'recovery_code',value:code);if(c.mounted)await showDialog<void>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Tiklash kodi','Recovery code','Код восстановления')),content:SelectableText(code),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('OK'))]));}}
 Future<void> recoverPin(BuildContext c)async{if(pinBusy)return;setState(()=>pinBusy=true);try{final method=await showModalBottomSheet<String>(context:c,showDragHandle:true,shape:RoundedRectangleBorder(borderRadius:BorderRadius.vertical(top:Radius.circular(26))),builder:(d)=>SafeArea(child:Padding(padding:const EdgeInsets.fromLTRB(16,0,16,16),child:Column(mainAxisSize:MainAxisSize.min,children:[Row(children:[Expanded(child:Text(tr('PIN-kodni tiklash','Reset PIN','Восстановление PIN'),style:const TextStyle(fontSize:20,fontWeight:FontWeight.w600))),IconButton(onPressed:()=>Navigator.pop(d),icon:const Icon(Icons.close))]),if(biometricEnabled)ListTile(leading:appEmoji('key','🔑',26),title:Text(tr('Biometrik tasdiqlash','Biometrics','Биометрия')),subtitle:Text(tr('Barmoq izi orqali','Fingerprint','Отпечаток пальца')),trailing:const Icon(Icons.chevron_right),onTap:()=>Navigator.pop(d,'bio')),ListTile(leading:appEmoji('locked','📱',26),title:Text(tr('Telefon himoyasi','Device credential','Защита телефона')),subtitle:Text(tr('PIN yoki grafik kalit','PIN or pattern','PIN или графический ключ')),trailing:const Icon(Icons.chevron_right),onTap:()=>Navigator.pop(d,'device'))]))));if(!c.mounted)return;bool ok=false;if(method=='bio'||method=='device'){ok=await authenticateDevice(biometricOnly:method=='bio');}else if(method=='google'){final uid=await secure.read(key:'recovery_uid');final user=FirebaseAuth.instance.currentUser;if(uid!=null&&user?.uid==uid){try{final account=await google.signIn();if(account!=null){final auth=await account.authentication;await user!.reauthenticateWithCredential(GoogleAuthProvider.credential(idToken:auth.idToken,accessToken:auth.accessToken));ok=user.uid==uid;}}catch(_){ok=false;}}}else if(method=='code'){final expected=await secure.read(key:'recovery_code');if(expected!=null&&c.mounted){final entered=await askPin(c,tr('Tiklash kodi','Recovery code','Код восстановления'),length:16);ok=entered==expected;}}if(!ok&&method!=null&&c.mounted){ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(method=='google'?tr('Google tiklash hisobi oldindan bog‘langan bo‘lishi va tasdiqlanishi kerak.','A previously linked Google account must be verified.','Подтвердите ранее привязанный аккаунт Google.'):method=='code'?tr('Oldindan yaratilgan tiklash kodi kerak yoki kod noto‘g‘ri.','A previously created recovery code is required or the code is incorrect.','Нужен ранее созданный код восстановления или код неверен.'):tr('Tasdiqlash bajarilmadi','Verification failed','Проверка не выполнена'))));}if(ok&&c.mounted&&await createPin(c)){if(method=='code')await secure.delete(key:'recovery_code');if(mounted){if(c.mounted){final messenger=ScaffoldMessenger.maybeOf(c);messenger?.clearSnackBars();messenger?.removeCurrentSnackBar();}setState(()=>locked=false);}}}finally{if(mounted)setState(()=>pinBusy=false);}}
 Widget lockScreen(BuildContext c){if(biometricEnabled&&!autoPrompted&&!pinBusy&&WidgetsBinding.instance.lifecycleState==AppLifecycleState.resumed){autoPrompted=true;WidgetsBinding.instance.addPostFrameCallback((_){if(mounted&&locked)biometricUnlock(c);});}return Scaffold(body:SafeArea(child:Center(child:SingleChildScrollView(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[_PinPad(errorTick:pinErrorTick,title:tr('PIN-kodni kiriting','Enter PIN','Введите PIN'),subtitle:tr('Moliya himoyalangan','Moliya is locked','Moliya заблокирована'),length:pin?.length??4,enabled:!pinBusy,onComplete:(v)async{if(pinBusy)return;setState(()=>pinBusy=true);try{if(await verifyPin(v)){if(!c.mounted)return;if(pin!.length!=4&&!await createPin(c))return;if(mounted){if(c.mounted){final messenger=ScaffoldMessenger.maybeOf(c);messenger?.clearSnackBars();messenger?.removeCurrentSnackBar();}setState(()=>locked=false);}}else if(c.mounted){setState(()=>pinErrorTick++);unawaited(HapticFeedback.heavyImpact());final messenger=ScaffoldMessenger.of(c);messenger.clearSnackBars();messenger.removeCurrentSnackBar();messenger.showSnackBar(SnackBar(backgroundColor:const Color(0xffb32635),duration:const Duration(seconds:2),behavior:SnackBarBehavior.floating,content:Text(retryAt!=null&&DateTime.now().isBefore(retryAt!)?tr('30 soniya kuting','Wait 30 seconds','Подождите 30 секунд'):tr('PIN noto‘g‘ri','Incorrect PIN','Неверный PIN'),style:const TextStyle(color:Colors.white))));}}finally{if(mounted)setState(()=>pinBusy=false);}},onBiometric:biometricEnabled?()=>biometricUnlock(c):null),TextButton(onPressed:pinBusy?null:()=>recoverPin(c),child:Text(tr('PIN esdan chiqdimi?','Forgot PIN?','Забыли PIN?')))])))));}
 List<Map<String,dynamic>> tx=[], goals=[];
 int page=0, period=0, theme=0;
 late bool welcomeDone;
 int introIndex=0;
 DateTime month=DateTime.now(); String? selected;
 List<String> get names=>[tr('Bosh sahifa','Home','Главная'),tr('Tarix','History','История'),tr('Statistika','Statistics','Статистика'),tr('Maqsadlar','Goals','Цели'),tr('Sozlamalar','Settings','Настройки')];
 final icons=[Icons.home_outlined,Icons.receipt_long_outlined,Icons.bar_chart_rounded,Icons.flag_outlined,Icons.settings_outlined];
 final green=const Color(0xff269e72), red=const Color(0xfffa535e);
 String day(DateTime d)=>DateFormat('yyyy-MM-dd').format(d);
 String digits(String v)=>v.replaceAll(RegExp(r'[^0-9]'),'');
 String grouped(String v)=>digits(v).replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'),(_)=>' ');
 int? parseAmount(String v)=>int.tryParse(digits(v));
 String money(num n)=>'${NumberFormat.decimalPattern('en_US').format(n).replaceAll(',', ' ')} ${currencyUnit}';

 late final LedgerStorage ledgerStore;
 String? ledgerUid;
 bool accountSwitching=false,ledgerLoadFailed=false;
 StreamSubscription<User?>? accountSubscription;
 final Set<String> legacyPrompted={};
 final Set<String> cloudConsentPrompted={};
 Timer? cloudTimer,cloudDebounce;
 bool cloudBusy=false;
 String cloudStatus='idle';
 Map<String,dynamic>? cloudBase;
 List<String> ledgerCustom=[],ledgerHidden=[];
 Map<String,int> ledgerLimits={};
 bool get cloudEnabled=>ledgerUid!=null&&(widget.prefs.getBool(scoped('cloudConsent'))??false);
 bool get cloudNeedsRestore=>cloudEnabled&&LedgerMerge.needsInitialRestore(cloudBase,tx,goals);
 String scoped(String field)=>ledgerStore.key(ledgerUid,field);
 @override void initState(){
  super.initState();WidgetsBinding.instance.addObserver(this);loadPin();
  ledgerStore=LedgerStorage(widget.prefs);ledgerUid=account?.uid;
  lang=(widget.prefs.getInt('introLang')??0).clamp(0,2).toInt();
  welcomeDone=widget.prefs.getBool('welcomeDone')??ledgerStore.hasLegacy;
  theme=widget.prefs.getInt('device_theme')??0;
  if(!widget.prefs.containsKey('device_theme')&&ledgerStore.hasLegacy){
   try{final old=jsonDecode(widget.prefs.getString('data')!) as Map;theme=(old['theme'] as int? ??0).clamp(0,2).toInt();}catch(_){}
   unawaited(widget.prefs.setInt('device_theme',theme));
  }
  loadLedger(ledgerUid);
  startCloudTimer();scheduleCloudSync();
  if(!Firebase.apps.isEmpty)accountSubscription=FirebaseAuth.instance.authStateChanges().listen((user){
   if(mounted&&!accountSwitching&&user?.uid!=ledgerUid)unawaited(handleExternalAccountChange());
  });
  WidgetsBinding.instance.addPostFrameCallback((_){if(mounted&&reminderEnabled)unawaited(configureReminder(true,TimeOfDay(hour:reminderHour,minute:reminderMinute),interactive:false));});
 }
 void loadLedger(String? uid){
  ledgerUid=uid;tx=[];goals=[];currency='UZS';order=[0,1,2,3,4];hidden=[];cloudBase=null;cloudStatus='idle';
  ledgerCustom=widget.prefs.getStringList(scoped('custom_categories'))??[];
  ledgerHidden=widget.prefs.getStringList(scoped('hidden_categories'))??[];
  ledgerLimits={for(final code in currencyCodes)if(widget.prefs.containsKey(scoped('monthly_limit_$code')))code:widget.prefs.getInt(scoped('monthly_limit_$code'))??0};
  selected=null;month=DateTime.now();period=0;addOpen=false;ledgerLoadFailed=false;
  try{
   final data=ledgerStore.read(uid);if(data==null)return;
   final loadedTx=List<Map<String,dynamic>>.from(data['tx']);
   final loadedGoals=List<Map<String,dynamic>>.from(data['goals']);
   final code=data['currency'];
   final loadedOrder=List<int>.from(data['order']??[0,1,2,3,4]);
   final loadedHidden=List<int>.from(data['hidden']??[]);
   tx=loadedTx;goals=loadedGoals;currency=code is String&&currencyCodes.contains(code)?code:'UZS';order=loadedOrder;hidden=loadedHidden;
   if(data['customCategories'] is List)ledgerCustom=List<String>.from(data['customCategories']);
   if(data['hiddenCategories'] is List)ledgerHidden=List<String>.from(data['hiddenCategories']);
   if(data['limits'] is Map)ledgerLimits=Map<String,int>.from(data['limits']);
   if(data['_cloudBase'] is Map)cloudBase=LedgerMerge.validate(data['_cloudBase']);
   ensureRecordIds();
  }catch(_){ledgerLoadFailed=true;recordDiagnostic(widget.prefs,'ledger_load');}
 }
 String recordId()=>base64Url.encode(List<int>.generate(18,(_)=>math.Random.secure().nextInt(256)));
 void ensureRecordIds(){for(final items in [tx,goals]){final seen=<String>{};for(final row in items){if(row['id'] is! String||(row['id'] as String).isEmpty||!seen.add(row['id'] as String)){row['id']=recordId();seen.add(row['id'] as String);}}}}
 Map<String,dynamic> ledgerSnapshot(){ensureRecordIds();return {'tx':tx,'goals':goals,'order':order,'hidden':hidden,'currency':currency,'customCategories':ledgerCustom,'hiddenCategories':ledgerHidden,'limits':ledgerLimits};}
 Future<void> persistLedger() async {
  if(ledgerLoadFailed)throw StateError('Ledger not loaded');
  await ledgerStore.write(ledgerUid,{...ledgerSnapshot(),if(cloudBase!=null)'_cloudBase':cloudBase});
 }
 void showAccountError(String message){
  if(mounted)reminderMessengerKey.currentState?.showSnackBar(SnackBar(content:Text(message)));
 }
 Future<void> save() async {
  if(mounted&&cloudEnabled)setState(()=>cloudStatus='pending');
  try{await persistLedger();scheduleCloudSync();}catch(_){recordDiagnostic(widget.prefs,'local_save');showAccountError(tr('Saqlashda xatolik','Save failed','Ошибка сохранения'));}
 }
 void change(VoidCallback f){if(accountSwitching||ledgerLoadFailed||cloudNeedsRestore)return;setState(f);unawaited(save());}
 void beginAccountSwitch(){cloudDebounce?.cancel();if(mounted)setState(()=>accountSwitching=true);}
 void finishAccountSwitch(){
  if(!mounted)return;
  final uid=account?.uid;
  setState((){if(ledgerUid!=uid){legacyPrompted.remove(scoped('data'));loadLedger(uid);page=0;}accountSwitching=false;});
  scheduleCloudSync();
 }
 Future<void> handleExternalAccountChange() async {
  if(accountSwitching)return;beginAccountSwitch();
  // The old ledger is persisted under its own UID, never under the new login.
  try{await persistLedger();}catch(_){recordDiagnostic(widget.prefs,'local_save');}
  if(mounted)navKey.currentState?.popUntil((route)=>route.isFirst);
  finishAccountSwitch();
 }
 void queueLegacyMigration(){
  if(!welcomeDone||!pinReady||locked||accountSwitching||ledgerLoadFailed||!ledgerStore.hasLegacy||tx.isNotEmpty||goals.isNotEmpty)return;
  final uid=ledgerUid,scope=scoped('data');
  if(legacyPrompted.contains(scope))return;
  legacyPrompted.add(scope);
  WidgetsBinding.instance.addPostFrameCallback((_) async {
   if(!mounted||locked||accountSwitching||ledgerUid!=uid||!ledgerStore.hasLegacy){legacyPrompted.remove(scope);return;}
   final c=navKey.currentState?.overlay?.context;
   if(c==null||!c.mounted){legacyPrompted.remove(scope);return;}
   final name=account?.email??tr('Hisobsiz rejim','Guest mode','Гостевой режим');
   final ok=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(
    title:Text(tr('Oldingi ma’lumotlar','Previous data','Предыдущие данные')),
    content:Text(tr('Eski versiyada yozuvlar qaysi hisobga tegishli ekani ajratilmagan. Ularni $name hisobiga ko‘chirasizmi? Faqat shu hisobga tegishli bo‘lsa tasdiqlang.','The old version did not separate account data. Move the previous records to $name? Confirm only if they belong here.','Старая версия не разделяла данные аккаунтов. Перенести записи в $name? Подтвердите, только если они принадлежат этому аккаунту.')),
    actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Keyin','Later','Позже'))),FilledButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Ko‘chirish','Move records','Перенести')))]));
   if(ok!=true||!mounted||accountSwitching||ledgerUid!=uid||tx.isNotEmpty||goals.isNotEmpty){if(mounted)setState((){});return;}
   beginAccountSwitch();
   try{await ledgerStore.migrateLegacy(uid,currencyCodes);if(mounted&&account?.uid==uid)setState(()=>loadLedger(uid));}
   catch(_){recordDiagnostic(widget.prefs,'legacy_migration');showAccountError(tr('Ko‘chirish amalga oshmadi. Eski ma’lumotlar saqlandi.','Migration failed. Previous data was retained.','Перенос не выполнен. Старые данные сохранены.'));}
   finally{finishAccountSwitch();}
  });
 }

 void startCloudTimer(){
  cloudTimer?.cancel();
  cloudTimer=Timer.periodic(const Duration(seconds:30),(_){if(mounted&&cloudEnabled&&!cloudBusy)unawaited(syncCloud());});
 }
 void scheduleCloudSync({Duration delay=const Duration(milliseconds:250)}){
  cloudDebounce?.cancel();
  if(!mounted||!cloudEnabled)return;
  cloudDebounce=Timer(delay,(){
   if(!mounted||!cloudEnabled||locked||accountSwitching)return;
   // Wait for the editor to close rather than dropping the save silently.
   if(cloudBusy||navKey.currentState?.canPop()==true){
    scheduleCloudSync(delay:const Duration(milliseconds:500));return;
   }
   unawaited(syncCloud());
  });
 }
 void queueInitialCloudRestore(){
  if(pinReady&&!locked&&!accountSwitching&&!ledgerLoadFailed&&cloudNeedsRestore&&cloudStatus=='idle'&&!cloudBusy&&!(cloudDebounce?.isActive??false))scheduleCloudSync();
 }
 Widget cloudRestoreScreen(BuildContext c)=>Scaffold(body:SafeArea(child:Center(child:Padding(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[
  if(cloudBusy||cloudStatus=='idle')const CircularProgressIndicator()else const Icon(Icons.cloud_sync_outlined,size:48),
  const SizedBox(height:18),
  Text(tr('Google hisobidagi ma’lumotlar tiklanmoqda','Restoring your Google account data','Восстановление данных аккаунта Google'),textAlign:TextAlign.center,style:const TextStyle(fontSize:20,fontWeight:FontWeight.w700)),
  const SizedBox(height:10),Text(account?.email??'',textAlign:TextAlign.center),
  const SizedBox(height:10),Text(cloudStatus=='idle'||cloudStatus=='busy'?tr('Bulutdagi maqsad va operatsiyalar tekshirilmoqda.','Checking your cloud goals and transactions.','Проверка целей и операций в облаке.'):cloudLabel(),textAlign:TextAlign.center),
  if(!cloudBusy&&cloudStatus!='idle')...[
   const SizedBox(height:16),FilledButton(onPressed:()=>syncCloud(),child:Text(tr('Qayta urinish','Retry','Повторить'))),
  ],
  TextButton(onPressed:cloudBusy?null:()=>loginSheet(c),child:Text(tr('Hisob','Account','Аккаунт')))
 ])))));
 Widget cloudIndicator()=>TextButton.icon(
  onPressed:cloudBusy?null:()async{if(!cloudEnabled){await askCloudConsent();}else if(cloudStatus=='conflict'){await resolveCloudConflict();}else{await syncCloud();}},
  icon:Icon(cloudStatus=='ok'?Icons.cloud_done_outlined:Icons.cloud_sync_outlined,size:17,color:cloudStatus=='ok'?green:null),
  label:Text(cloudLabel(),textAlign:TextAlign.center,style:TextStyle(fontSize:12,color:cloudStatus=='ok'?green:null)));

 String cloudLabel(){
  if(!cloudEnabled)return tr('Bulut sinxronlash o‘chiq','Cloud sync off','Синхронизация выключена');
  return switch(cloudStatus){
   'busy'=>tr('Sinxronlanmoqda…','Syncing…','Синхронизация…'),
   'ok'=>tr('Bulut bilan sinxronlangan','Synced with cloud','Синхронизировано'),
   'conflict'=>tr('Yozuvlar farq qiladi — tekshiring','Conflicting records — review','Конфликт записей — проверьте'),
   'permission'=>tr('Bulut ruxsati hali sozlanmagan','Cloud access is not configured','Доступ к облаку не настроен'),
   'large'=>tr('Bulut hajmi chegarasiga yetildi','Cloud size limit reached','Достигнут лимит облака'),
   'offline'=>tr('Bulutga ulanilmadi. Internetni tekshirib qayta urining.','Could not reach cloud. Check internet and retry.','Нет подключения к облаку. Проверьте интернет.'),
   'invalid'=>tr('Bulut nusxasini o‘qib bo‘lmadi. Qayta urining.','Could not read cloud copy. Retry.','Не удалось прочитать облачную копию.'),
   _=>tr('Telefonda saqlandi, sinxronlash kutilmoqda','Saved on phone; sync pending','Сохранено на телефоне; ожидает синхронизации')};
 }
 void queueCloudConsent(){
  if(!welcomeDone||!pinReady||locked||accountSwitching||ledgerLoadFailed||ledgerUid==null||widget.prefs.containsKey(scoped('cloudConsent')))return;
  final uid=ledgerUid!;
  if(cloudConsentPrompted.contains(uid))return;
  cloudConsentPrompted.add(uid);
  WidgetsBinding.instance.addPostFrameCallback((_) async {
   if(!mounted||ledgerUid!=uid||locked||accountSwitching||navKey.currentState?.canPop()==true){cloudConsentPrompted.remove(uid);return;}
   await askCloudConsent();
  });
 }
 Future<void> askCloudConsent()async{
  final uid=ledgerUid,c=navKey.currentState?.overlay?.context;
  if(uid==null||account?.uid!=uid||c==null||!c.mounted)return;
  final yes=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(
   title:Text(tr('Bulut sinxronlash','Cloud sync','Синхронизация')),
   content:Text(tr('Daromad, xarajat, maqsad va moliyaviy sozlamalar Google hisobingizga bog‘langan Firebase bulutida saqlanadi. Shu hisob bilan boshqa telefonda tiklash mumkin. Hisobsiz yozuvlar, PIN va biometrik ma’lumotlar yuborilmaydi.','Income, expenses, goals and financial settings are stored in Firebase cloud under your Google account so you can restore them on another phone. Guest records, PIN and biometrics are not uploaded.','Доходы, расходы, цели и финансовые настройки будут храниться в Firebase под вашим Google аккаунтом. Гостевые данные, PIN и биометрия не отправляются.')),
   actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Faqat telefonda','On this phone only','Только на телефоне'))),FilledButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Sinxronlashni yoqish','Enable sync','Включить синхронизацию')))]));
  if(!mounted||ledgerUid!=uid||yes==null)return;
  if(!await widget.prefs.setBool(ledgerStore.key(uid,'cloudConsent'),yes)){showAccountError(tr('Sozlama saqlanmadi','Setting not saved','Настройка не сохранена'));return;}
  if(mounted)setState(()=>cloudStatus='idle');
  if(yes)scheduleCloudSync();
 }
 bool cloudScope(String uid,{bool duringSwitch=false})=>mounted&&ledgerUid==uid&&account?.uid==uid&&cloudEnabled&&(!accountSwitching||duringSwitch);
 void applyCloudLedger(Map<String,dynamic> value,Map<String,dynamic> base){
  tx=List<Map<String,dynamic>>.from(value['tx']);goals=List<Map<String,dynamic>>.from(value['goals']);
  currency=value['currency'] as String;order=List<int>.from(value['order']);hidden=List<int>.from(value['hidden']);
  ledgerCustom=List<String>.from(value['customCategories']);ledgerHidden=List<String>.from(value['hiddenCategories']);ledgerLimits=Map<String,int>.from(value['limits']);cloudBase=LedgerMerge.copy(base);
 }
 Future<bool> syncCloud({bool duringSwitch=false,bool? preferLocal})async{
  final uid=ledgerUid;
  if(uid==null||!cloudScope(uid,duringSwitch:duringSwitch)||cloudBusy||ledgerLoadFailed||locked||(!duringSwitch&&navKey.currentState?.canPop()==true))return false;
  cloudBusy=true;if(mounted)setState(()=>cloudStatus='busy');
  try{
   final local=LedgerMerge.validate(ledgerSnapshot()),base=cloudBase==null?null:LedgerMerge.copy(cloudBase!);
   await persistLedger();
   if(!cloudScope(uid,duringSwitch:duringSwitch))return false;
   final ref=FirebaseFirestore.instance.collection('users').doc(uid);
   final result=await FirebaseFirestore.instance.runTransaction<Map<String,dynamic>>((transaction)async{
    if(!cloudScope(uid,duringSwitch:duringSwitch))throw StateError('Account changed');
    final doc=await transaction.get(ref),data=doc.data();
    final payload=data?['payload'];
    final remote=payload==null?null:LedgerMerge.validate(jsonDecode(payload as String));
    if(preferLocal!=null&&remote!=null){
     // Explicit conflict resolution keeps both input snapshots locally before replacing anything.
     final backup=jsonEncode({'phone':local,'cloud':remote});
     if(!await widget.prefs.setString(ledgerStore.key(uid,'cloudConflictBackup'),backup))throw StateError('Backup failed');
    }
    final merged=LedgerMerge.merge(base,local,remote,preferLocal:preferLocal);
    if(remote==null||!LedgerMerge.same(merged,remote)){
     final encoded=jsonEncode(merged);
     if(utf8.encode(encoded).length>750000)throw StateError('Cloud size');
     final rev=data?['revision']??0;if(rev is! int||rev<0)throw const FormatException('Revision');
     if(!cloudScope(uid,duringSwitch:duringSwitch))throw StateError('Account changed');
     transaction.set(ref,{'schemaVersion':2,'revision':rev+1,'payload':encoded,'updatedAt':FieldValue.serverTimestamp()});
    }
    return merged;
   },timeout:const Duration(seconds:15),maxAttempts:3);
   if(!cloudScope(uid,duringSwitch:duringSwitch))return false;
   // Do not replace records while an edit dialog holds old references.
   if(!duringSwitch&&navKey.currentState?.canPop()==true){if(mounted)setState(()=>cloudStatus='pending');scheduleCloudSync(delay:const Duration(milliseconds:500));return false;}
   final current=LedgerMerge.validate(ledgerSnapshot());
   final rebased=LedgerMerge.merge(local,current,result);
   if(mounted)setState(()=>applyCloudLedger(rebased,result));
   await persistLedger();
   if(!cloudScope(uid,duringSwitch:duringSwitch))return false;
   final confirmed=LedgerMerge.same(ledgerSnapshot(),result);
   if(mounted)setState(()=>cloudStatus=confirmed?'ok':'pending');
   if(!confirmed)scheduleCloudSync();
   return confirmed;
  }on CloudConflict{
   if(cloudScope(uid,duringSwitch:duringSwitch))setState(()=>cloudStatus='conflict');return false;
  }catch(e){
   if(cloudScope(uid,duringSwitch:duringSwitch))setState(()=>cloudStatus=e is FirebaseException&&e.code=='permission-denied'?'permission':e is StateError&&e.message=='Cloud size'?'large':e is FormatException?'invalid':'offline');
   return false;
  }finally{cloudBusy=false;}
 }
 Future<void> resolveCloudConflict()async{
  final c=navKey.currentState?.overlay?.context,uid=ledgerUid;
  if(c==null||!c.mounted||uid==null||!cloudEnabled)return;
  final choice=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(
   title:Text(tr('Sinxronlashdagi farq','Sync conflict','Конфликт синхронизации')),
   content:Text(tr('Telefon va bulutdagi yozuvlar bir-biridan farq qiladi. Qaysi nusxadagi farqli yozuvlarni saqlashni tanlang. Ikkala nusxa ham telefonda zaxira sifatida saqlanadi.','Phone and cloud records differ. Choose which version wins conflicting changes. Both input versions are retained as a local backup.','Записи телефона и облака отличаются. Выберите версию для конфликтующих данных. Обе версии будут сохранены локально для резервного восстановления.')),
   actions:[TextButton(onPressed:()=>Navigator.pop(d),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Telefon','Phone','Телефон'))),FilledButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bulut','Cloud','Облако')))]));
  if(choice!=null&&mounted&&ledgerUid==uid)await syncCloud(preferLocal:choice);
 }
 Future<bool> syncBeforeSignOut()async{
  if(!cloudEnabled)return true;
  // An in-flight write can be invalidated by beginning an account switch.
  // Wait for it to settle before starting the final server transaction.
  for(var i=0;cloudBusy&&i<60;i++){await Future<void>.delayed(const Duration(milliseconds:250));}
  if(!mounted)return false;
  if(await syncCloud(duringSwitch:true))return true;
  final c=navKey.currentState?.overlay?.context;
  if(c==null||!c.mounted)return false;
  return await showDialog<bool>(context:c,builder:(d)=>AlertDialog(
   title:Text(tr('Bulutga saqlanmadi','Not saved to cloud','Не сохранено в облаке')),
   content:Text(tr('Ma’lumotlar telefonda qoladi. Bulutga saqlanmaguncha ilovani o‘chirib yubormang. Hisobdan baribir chiqasizmi?','Records remain on this phone. Do not uninstall the app until they are saved to cloud. Sign out anyway?','Записи останутся на телефоне. Не удаляйте приложение до сохранения в облаке. Всё равно выйти?')),
   actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),FilledButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Hisobdan chiqish','Sign out','Выйти')))]))??false;
 }

 num sum(List<Map<String,dynamic>> a,String type){num total=0;for(final t in a){if(t['type']==type)total+=t['amount'] as num;}return total;}
 List<Map<String,dynamic>> get filtered{
 final n=DateTime.now();final today=DateTime(n.year,n.month,n.day);
 final start=[today,today.subtract(Duration(days:today.weekday-1)),DateTime(n.year,n.month),DateTime(n.year)][period];
 final firstDay=day(start),lastDay=day(today);
 return tx.where((t)=>t['date'].compareTo(firstDay)>=0&&t['date'].compareTo(lastDay)<=0).toList();
 }
 String emoji(String s){s=s.toLowerCase();if(s.contains('ish')||s.contains('maosh'))return '💼';if(s.contains('ovqat'))return '🍔';if(s.contains('transport'))return '🚕';if(s.contains('noutbuk')||s.contains('kompyuter'))return '💻';if(s.contains('telefon'))return '📱';if(s.contains('ta’lim')||s.contains('kitob'))return '📚';if(s.contains('uy'))return '🏠';if(s.contains('savdo'))return '🛍️';if(s.contains('dori')||s.contains('sog‘liq'))return '💊';if(s.contains('stol')||s.contains('stul'))return '🪑';if(s.contains('avto')||s.contains('benzin'))return '🚗';if(s.contains('internet'))return '🌐';if(s.contains('boshqa'))return '📦';if(s=='pul')return '💸';return '💰';}
 @override Widget build(BuildContext context){
 queueLegacyMigration();queueCloudConsent();queueInitialCloudRestore();
 final seed=theme==2?Colors.cyan:const Color(0xfffa535e);
 final dark=theme!=1;
 final bg=theme==2?const Color(0xff101c2a):dark?const Color(0xff101012):const Color(0xfff5f6f8);
 final surface=theme==2?const Color(0xff1b2b3c):dark?const Color(0xff1c1c1f):Colors.white;
 final base=ThemeData(useMaterial3:true,highlightColor:Colors.transparent,splashColor:Colors.transparent,hoverColor:Colors.transparent,scaffoldBackgroundColor:bg,cardColor:surface,colorScheme:ColorScheme.fromSeed(seedColor:seed,brightness:dark?Brightness.dark:Brightness.light).copyWith(surface:surface,primary:seed,onPrimary:Colors.white,onSurface:dark?const Color(0xfff5f5f5):const Color(0xff18181a),surfaceContainerLow:surface,surfaceContainerHigh:surface),appBarTheme:AppBarTheme(backgroundColor:bg,scrolledUnderElevation:0),filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(minimumSize:const Size(0,52),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18)))));
 return MaterialApp(navigatorKey:navKey,scaffoldMessengerKey:reminderMessengerKey,locale:Locale(['uz','en','ru'][lang]),supportedLocales:const [Locale('uz'),Locale('en'),Locale('ru')],localizationsDelegates:GlobalMaterialLocalizations.delegates,debugShowCheckedModeBanner:false,title:'Moliya',theme:base.copyWith(textTheme:emojiTextTheme(GoogleFonts.poppinsTextTheme(base.textTheme))),themeAnimationDuration:const Duration(milliseconds:300),home:Builder(builder:(c)=>!pinReady?Scaffold(body:Center(child:pinLoadError?TextButton(onPressed:loadPin,child:Text(tr('Qayta urinish','Retry','Повторить'))):const SizedBox.shrink())):locked?lockScreen(c):accountSwitching?const Scaffold(body:Center(child:CircularProgressIndicator())):ledgerLoadFailed?Scaffold(body:Center(child:TextButton(onPressed:()=>setState(()=>loadLedger(ledgerUid)),child:Text(tr('Ma’lumotlarni qayta yuklash','Reload data','Перезагрузить данные'))))):welcomeDone&&cloudNeedsRestore?cloudRestoreScreen(c):welcomeDone?Stack(children:[Scaffold(
 appBar:AppBar(toolbarHeight:72,title:(page==0||page==2)?GestureDetector(onTap:()=>choosePeriod(c),child:pill(Row(mainAxisSize:MainAxisSize.min,children:[Text([tr('Bugun','Today','Сегодня'),tr('Hafta','Week','Неделя'),tr('Oy','Month','Месяц'),tr('Yil','Year','Год')][period],style:const TextStyle(fontSize:16,fontWeight:FontWeight.w600)),const SizedBox(width:8),const Icon(Icons.keyboard_arrow_down,size:20)]))):Text(names[page],style:const TextStyle(fontSize:24,fontWeight:FontWeight.w700)),leading:(page==4||page==1)?IconButton(tooltip:tr('Orqaga','Back','Назад'),icon:const Icon(Icons.arrow_back),onPressed:()=>setState(()=>page=0)):null,actions:[if(page==2)...[roundAction(Icons.calendar_today_outlined,()=>setState(()=>page=1)),roundAction(Icons.settings_outlined,()=>configureAnalysis(c)),const SizedBox(width:12)],if(page==0)...[roundAction(Icons.calendar_today_outlined,()=>setState(()=>page=1)),roundAction(Icons.settings_outlined,()=>setState(()=>page=4)),const SizedBox(width:12)]]),
 body:SafeArea(child:AnimatedSwitcher(duration:const Duration(milliseconds:280),transitionBuilder:(child,animation)=>FadeTransition(opacity:animation,child:SlideTransition(position:Tween<Offset>(begin:const Offset(0,.025),end:Offset.zero).animate(animation),child:child)),child:Builder(key:ValueKey(page),builder:(context){final items=<Widget>[if(ledgerUid!=null&&page!=4)cloudIndicator(),...content(context)];return ListView.builder(padding:const EdgeInsets.all(16),itemCount:items.length,itemBuilder:(_,i)=>items[i]);}))),
 bottomNavigationBar:SafeArea(top:false,child:Padding(padding:const EdgeInsets.fromLTRB(16,8,16,12),child:Row(children:[
 Container(height:58,padding:const EdgeInsets.all(5),decoration:BoxDecoration(color:surface,borderRadius:BorderRadius.circular(40),border:Border.all(color:Colors.grey.withAlpha(45))),child:Row(mainAxisSize:MainAxisSize.min,children:[0,2,3].map((i)=>SizedBox(width:60,height:48,child:Tooltip(message:names[i],child:InkWell(borderRadius:BorderRadius.circular(40),onTap:()=>setState(()=>page=i),child:AnimatedContainer(duration:const Duration(milliseconds:220),decoration:BoxDecoration(color:page==i?Colors.grey.withAlpha(48):Colors.transparent,borderRadius:BorderRadius.circular(40)),child:Icon(icons[i],size:23,color:page==i?seed:Colors.grey)))))).toList())),
 const Spacer(),
 const SizedBox(width:80)
 ]))),

 ),Positioned.fill(child:IgnorePointer(ignoring:!addOpen,child:TweenAnimationBuilder<double>(tween:Tween<double>(end:addOpen?1:0),duration:const Duration(milliseconds:260),curve:Curves.easeInOut,builder:(context,v,child)=>v==0?const SizedBox.shrink():ClipRect(child:BackdropFilter(filter:ImageFilter.blur(sigmaX:8*v,sigmaY:8*v),child:GestureDetector(onTap:()=>setState(()=>addOpen=false),child:ColoredBox(color:Colors.black.withAlpha((85*v).round())))))))),
 Positioned(left:24,right:20,bottom:MediaQuery.of(c).padding.bottom+90,child:IgnorePointer(ignoring:!addOpen,child:AnimatedSlide(duration:const Duration(milliseconds:260),curve:Curves.easeOutCubic,offset:addOpen?Offset.zero:const Offset(0,.15),child:AnimatedOpacity(duration:const Duration(milliseconds:220),opacity:addOpen?1:0,child:Column(mainAxisSize:MainAxisSize.min,children:[
 for(final item in [(tr('Daromad qo‘shish','Add income','Добавить доход'),'in',Icons.add_circle_outline,green),(tr('Xarajat qo‘shish','Add expense','Добавить расход'),'out',Icons.remove_circle_outline,red)]) Padding(padding:const EdgeInsets.only(bottom:10),child:Material(color:surface,borderRadius:BorderRadius.circular(22),child:ListTile(contentPadding:const EdgeInsets.symmetric(horizontal:18,vertical:6),leading:Icon(item.$3,color:item.$4,size:28),title:Text(item.$1,style:TextStyle(color:item.$4,fontWeight:FontWeight.w600)),trailing:const Icon(Icons.chevron_right),onTap:()async{setState(()=>addOpen=false);await Future<void>.delayed(const Duration(milliseconds:260));if(c.mounted)await editTx(c,null,item.$2);})))
 ]))))),
 Positioned(right:16,bottom:MediaQuery.of(c).padding.bottom+12,child:Material(color:seed,shape:const CircleBorder(),elevation:4,shadowColor:seed.withAlpha(80),child:InkWell(customBorder:const CircleBorder(),onTap:()=>setState(()=>addOpen=!addOpen),child:SizedBox(width:66,height:66,child:AnimatedRotation(turns:addOpen ? 0.125 : 0.0,duration:const Duration(milliseconds:260),curve:Curves.easeInOutCubic,child:const Icon(Icons.add,size:34,color:Colors.white))))))
 ]):welcome(c)));
 }
 void finishWelcome(){setState(()=>welcomeDone=true);widget.prefs.setBool('welcomeDone',true);}
 int lang=0;
 String currency='UZS';
 final currencyCodes=['UZS','USD','RUB','EUR','KZT','GBP'];
 String get currencyUnit=>currency=='UZS'?tr('so‘m','UZS','сум'):currency;
 String currencyName(String code)=>switch(code){
 'UZS'=>tr('O‘zbek so‘mi','Uzbekistani som','Узбекский сум'),
 'USD'=>tr('AQSH dollari','US dollar','Доллар США'),
 'RUB'=>tr('Rossiya rubli','Russian ruble','Российский рубль'),
 'EUR'=>tr('Yevro','Euro','Евро'),
 'KZT'=>tr('Qozog‘iston tengesi','Kazakhstani tenge','Казахстанский тенге'),
 _=>tr('Britaniya funti','British pound','Британский фунт')};
 Future<void> chooseCurrency(BuildContext c)async{
 final next=await showModalBottomSheet<String>(context:c,showDragHandle:true,builder:(d)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[
 for(final code in currencyCodes)ListTile(leading:Text(code),title:Text(currencyName(code)),trailing:code==currency?Icon(Icons.check,color:green):null,onTap:()=>Navigator.pop(d,code))
 ])));
 if(next==null||next==currency||!mounted||!c.mounted)return;
 if(tx.isNotEmpty||goals.isNotEmpty){
 await showDialog<void>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Valyutani o‘zgartirish','Change currency','Смена валюты')),content:Text(tr('Valyuta faqat bo‘sh hisobda o‘zgartiriladi.','Currency can only be changed for an empty ledger.','Валюта меняется только при отсутствии операций и целей.')),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:const Text('OK'))]));
 return;
 }
 setState(()=>currency=next);await save();
 }

 List<String> get customCategories=>List<String>.from(ledgerCustom);
 List<String> get hiddenCategories=>List<String>.from(ledgerHidden);
 List<String> get allCategories=>{...categoryTranslations.map((r)=>r[0]),...customCategories,...tx.map((t)=>t['cat'] as String)}.toList();
 Future<void> editCategory(BuildContext c,[String? old])async{
 String name=old??'';
 final result=await showDialog<String>(context:c,builder:(d)=>AlertDialog(title:Text(old==null?tr('Yangi kategoriya','New category','Новая категория'):tr('Kategoriyani tahrirlash','Edit category','Изменить категорию')),content:TextFormField(initialValue:name,maxLength:40,onChanged:(v)=>name=v,decoration:InputDecoration(labelText:tr('Nomi','Name','Название'))),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:(){final n=name.trim();if(n.isNotEmpty)Navigator.pop(d,n);},child:Text(tr('Saqlash','Save','Сохранить')))]));
 if(result==null||result==old||!mounted)return;
 if(allCategories.any((k)=>k.toLowerCase()==result.toLowerCase())||categoryTranslations.any((r)=>r.any((k)=>k.toLowerCase()==result.toLowerCase()))){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Bu kategoriya mavjud','Category already exists','Категория уже существует'))));return;}
 final list=customCategories;final hidden=hiddenCategories;if(old!=null){list.remove(old);if(hidden.remove(old))hidden.add(result);}list.add(result);
 if(mounted)change((){ledgerCustom=list;ledgerHidden=hidden;if(old!=null){for(final t in tx){if(t['cat']==old)t['cat']=result;}}});
 }
 Future<void> manageCategories(BuildContext c)async{
 await showModalBottomSheet<void>(context:c,isScrollControlled:true,showDragHandle:true,builder:(d)=>StatefulBuilder(builder:(d,local)=>SafeArea(child:SizedBox(height:MediaQuery.of(d).size.height*.75,child:ListView(padding:const EdgeInsets.all(16),children:[
 Row(children:[Expanded(child:Text(tr('Kategoriyalar','Categories','Категории'),style:const TextStyle(fontSize:22,fontWeight:FontWeight.w700))),IconButton(onPressed:()async{await editCategory(d);if(d.mounted)local((){});},icon:const Icon(Icons.add_circle_outline))]),
 for(final k in allCategories)ListTile(leading:Text(emoji(k)),title:Text(categoryName(k)),trailing:Row(mainAxisSize:MainAxisSize.min,children:[
 if(!categoryTranslations.any((r)=>r[0]==k))...[
 IconButton(icon:const Icon(Icons.edit_outlined,size:19),onPressed:()async{await editCategory(d,k);if(d.mounted)local((){});}),
 IconButton(icon:Icon(Icons.delete_outline,size:19,color:red),onPressed:()async{if(!await confirm(d)||!d.mounted)return;final list=customCategories..remove(k);final hidden=hiddenCategories..remove(k);if(mounted)change((){ledgerCustom=list;ledgerHidden=hidden;for(final t in tx){if(t['cat']==k)t['cat']='Boshqa';}});if(d.mounted)local((){});})],
 Checkbox(value:!hiddenCategories.contains(k),onChanged:(v)async{final list=hiddenCategories;if(v==true){list.remove(k);}else if(!list.contains(k)){list.add(k);}if(mounted)change(()=>ledgerHidden=list);if(d.mounted)local((){});})]))
 ])))));
 }
 final categoryTranslations=<List<String>>[['Ish','Work','Работа'],['Oziq-ovqat','Food','Продукты'],['Transport','Transport','Транспорт'],['Savdo','Shopping','Покупки'],['Ta’lim','Education','Образование'],['Uy','Home','Дом'],['Boshqa','Other','Другое'],['Pul','Money','Деньги']];
 String categoryName(String k){for(final row in categoryTranslations){if(row.any((v)=>v.toLowerCase()==k.toLowerCase()))return row[lang];}return k;}
 String categoryKey(String k){for(final row in categoryTranslations){if(row.any((v)=>v.toLowerCase()==k.toLowerCase()))return row[0];}return k;}
 List<String> get monthNames=>[['Yan','Fev','Mar','Apr','May','Iyn','Iyl','Avg','Sen','Okt','Noy','Dek'],['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'],['Янв','Фев','Мар','Апр','Май','Июн','Июл','Авг','Сен','Окт','Ноя','Дек']][lang];
 List<String> get weekNames=>[['Dush','Sesh','Chor','Pay','Juma','Shan','Yak'],['Mon','Tue','Wed','Thu','Fri','Sat','Sun'],['Пн','Вт','Ср','Чт','Пт','Сб','Вс']][lang];
 Future<void> chooseLanguage(BuildContext c)async{final i=await showModalBottomSheet<int>(context:c,showDragHandle:true,builder:(d)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:List.generate(3,(i)=>ListTile(leading:Text(['🇺🇿','🇬🇧','🇷🇺'][i]),title:Text(['O‘zbekcha','English','Русский'][i]),trailing:i==lang?Icon(Icons.check,color:green):null,onTap:()=>Navigator.pop(d,i))))));if(i!=null&&mounted){setState(()=>lang=i);widget.prefs.setInt('introLang',i);}}

 String tr(String uz,String en,String ru)=>[uz,en,ru][lang];
 Widget introCard(BuildContext c){
 final unit=currencyUnit;
 Widget line(String label,String value,Color color)=>Padding(padding:const EdgeInsets.symmetric(vertical:5),child:Row(children:[Expanded(child:Text(label,style:const TextStyle(fontSize:12))),Text(value,style:TextStyle(color:color,fontWeight:FontWeight.w700,fontSize:13))]));
 return TweenAnimationBuilder<double>(tween:Tween(begin:0,end:1),duration:const Duration(milliseconds:2200),curve:Curves.easeInOutCubic,builder:(context,t,child){String amount(int n)=>NumberFormat.decimalPattern('en_US').format((n*t).round()).replaceAll(',', ' ');return Container(width:double.infinity,padding:const EdgeInsets.all(18),decoration:BoxDecoration(color:Theme.of(c).cardColor,borderRadius:BorderRadius.circular(24),border:Border.all(color:Colors.grey.withAlpha(40))),child:Column(children:[
 Text(tr('Namuna','Example','Пример'),style:const TextStyle(color:Colors.grey,fontSize:11)),
 if(introIndex==0)...[
 Text(tr('Umumiy balans','Total balance','Общий баланс'),style:const TextStyle(fontSize:13)),
 Text(amount(1200000),style:const TextStyle(fontSize:34,fontWeight:FontWeight.w900)),
 Text(unit,style:const TextStyle(color:Colors.grey)),
 const SizedBox(height:12),
 line(tr('↑ Daromad','↑ Income','↑ Доход'),amount(2000000),green),
 line(tr('↓ Xarajat','↓ Expenses','↓ Расход'),amount(800000),red),
 ]else if(introIndex==1)...[
 Text(tr('Oylik xarajatlar','Monthly expenses','Расходы за месяц'),style:const TextStyle(fontWeight:FontWeight.w700)),
 const SizedBox(height:12),
 SizedBox(height:112,width:112,child:Stack(alignment:Alignment.center,children:[
 CustomPaint(size:const Size(112,112),painter:_IntroRing(t)),
 Column(mainAxisSize:MainAxisSize.min,children:[Text(amount(800000),style:const TextStyle(fontWeight:FontWeight.w800,fontSize:15)),Text(unit,style:const TextStyle(fontSize:10,color:Colors.grey))])
 ])),
 const SizedBox(height:10),
 line(tr('🛒 Oziq-ovqat','🛒 Food','🛒 Продукты'),'${(50*t).round()}%',red),
 line(tr('🚕 Transport','🚕 Transport','🚕 Транспорт'),'${(30*t).round()}%',Colors.blue),
 line(tr('🏠 Uy','🏠 Home','🏠 Дом'),'${(20*t).round()}%',Colors.orange),
 ]else...[
 Row(mainAxisAlignment:MainAxisAlignment.center,children:[Transform.scale(scale:1-.12*math.sin(math.pi*(t*4).clamp(0.0,1.0)),child:Container(padding:const EdgeInsets.symmetric(horizontal:12,vertical:6),decoration:BoxDecoration(color:green.withAlpha(35),borderRadius:BorderRadius.circular(20)),child:Row(mainAxisSize:MainAxisSize.min,children:[Icon(t>.25?Icons.check:Icons.add,size:16,color:green),const SizedBox(width:5),Text(tr('Maqsad qo‘shish','Add goal','Добавить цель'),style:TextStyle(color:green,fontSize:11))])))]),const SizedBox(height:8),
 Row(children:[Transform.scale(scale:Curves.easeOutBack.transform((t*2).clamp(0.0,1.0).toDouble()),child:const Text('💻',style:TextStyle(fontSize:32))),const SizedBox(width:10),Expanded(child:Text(tr('Noutbuk','Laptop','Ноутбук'),style:const TextStyle(fontWeight:FontWeight.w700,fontSize:18))),Text('${(65*t).round()}%',style:TextStyle(color:green,fontWeight:FontWeight.w800))]),
 const SizedBox(height:12),
 Text(amount(1300000),style:const TextStyle(fontSize:30,fontWeight:FontWeight.w900)),
 Text(tr('2 000 000 $currencyUnit dan','of 2 000 000 $currencyUnit','из 2 000 000 $currencyUnit'),style:const TextStyle(color:Colors.grey,fontSize:12)),
 const SizedBox(height:12),LinearProgressIndicator(value:.65*t,color:green,backgroundColor:Colors.grey.withAlpha(45),borderRadius:BorderRadius.circular(10)),
 const SizedBox(height:10),line(tr('Yig‘ildi','Saved','Накоплено'),amount(1300000),green),line(tr('Qoldi','Remaining','Осталось'),NumberFormat.decimalPattern('en_US').format(2000000-(1300000*t).round()).replaceAll(',', ' '),Colors.grey)
 ]
 ]));});
 }
 final google=GoogleSignIn(serverClientId:'717523645312-k2bha7b0sq0csmjnhbi7loi9ijojvn5d.apps.googleusercontent.com');
 User? get account=>Firebase.apps.isEmpty?null:FirebaseAuth.instance.currentUser;
 Future<void> deleteMoliyaAccount(BuildContext c)async{
 final user=account;if(user==null)return;
 final ok=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Moliya hisobini o‘chirish','Delete Moliya account','Удалить аккаунт Moliya')),content:Text(tr('Moliya hisobi, shu hisobning telefondagi va bulutdagi operatsiyalari hamda maqsadlari butunlay o‘chiriladi. Google hisobingiz o‘chirilmaydi. Tashqi zaxira nusxalari saqlanadi.','Your Moliya account and its phone and cloud transactions and goals will be permanently deleted. Your Google account and external backups will remain.','Аккаунт Moliya и его операции и цели на телефоне и в облаке будут удалены навсегда. Аккаунт Google и внешние копии сохранятся.')),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Butunlay o‘chirish','Delete permanently','Удалить навсегда'),style:TextStyle(color:red)))]));
 if(ok!=true||!c.mounted||accountSwitching)return;
 if(cloudBusy){showAccountError(tr('Sinxronlash tugashini kuting','Wait for sync to finish','Дождитесь синхронизации'));return;}
 beginAccountSwitch();
 try{
 await persistLedger();
 await google.signOut();
 final selected=await google.signIn();if(selected==null)return;
 final auth=await selected.authentication;
 await user.reauthenticateWithCredential(GoogleAuthProvider.credential(accessToken:auth.accessToken,idToken:auth.idToken));
 final root=FirebaseFirestore.instance.collection('users').doc(user.uid);
 while(true){final docs=await root.collection('diagnostics').limit(200).get(const GetOptions(source:Source.server));if(docs.docs.isEmpty)break;final batch=FirebaseFirestore.instance.batch();for(final doc in docs.docs){batch.delete(doc.reference);}await batch.commit();}
 await root.delete();
 await user.delete();
 await ledgerStore.deleteScope(user.uid);
 if(await secure.read(key:'recovery_uid')==user.uid)await secure.delete(key:'recovery_uid');
 try{await google.signOut();}catch(_){}
 if(c.mounted)Navigator.pop(c);
 }catch(_){showAccountError(tr('O‘chirish to‘liq yakunlanmadi. Qayta urinib ko‘ring.','Deletion did not finish. Please try again.','Удаление не завершено. Повторите попытку.'));}
 finally{finishAccountSwitch();}
 }
 Future<void> loginSheet(BuildContext c,{bool returning=false})async{
 bool busy=false;
 await showGeneralDialog<void>(context:c,barrierDismissible:true,barrierLabel:MaterialLocalizations.of(c).modalBarrierDismissLabel,barrierColor:Colors.transparent,transitionDuration:const Duration(milliseconds:360),pageBuilder:(context,animation,secondaryAnimation)=>Stack(children:[Positioned.fill(child:GestureDetector(onTap:()=>Navigator.of(context).pop(),child:AnimatedBuilder(animation:animation,builder:(_,__) {final t=Curves.easeInOutCubic.transform(animation.value.clamp(0.0,1.0).toDouble());return ClipRect(child:BackdropFilter(filter:ImageFilter.blur(sigmaX:4*t,sigmaY:4*t),child:ColoredBox(color:Colors.black.withAlpha((65*t).round()))));}))),Align(alignment:Alignment.bottomCenter,child:SlideTransition(position:Tween<Offset>(begin:const Offset(0,1),end:Offset.zero).animate(CurvedAnimation(parent:animation,curve:Curves.easeInOutCubic)),child:Material(color:Theme.of(context).colorScheme.surface,borderRadius:const BorderRadius.vertical(top:Radius.circular(28)),clipBehavior:Clip.antiAlias,child:Column(mainAxisSize:MainAxisSize.min,children:[const SizedBox(height:16),Container(width:32,height:4,decoration:BoxDecoration(color:Colors.grey,borderRadius:BorderRadius.circular(4))),const SizedBox(height:12),StatefulBuilder(builder:(d,local)=>SafeArea(child:Padding(padding:const EdgeInsets.fromLTRB(24,0,24,24),child:Column(mainAxisSize:MainAxisSize.min,children:[
 Row(children:[Expanded(child:Text(account!=null?tr('Hisob','Account','Аккаунт'):returning?tr('Hisobingizga kirish','Sign in to your account','Вход в аккаунт'):tr('Salom, xush kelibsiz 👋','Hello, welcome 👋','Здравствуйте 👋'),style:const TextStyle(fontSize:25,fontWeight:FontWeight.w800))),IconButton(onPressed:busy?null:()=>Navigator.pop(d),icon:const Icon(Icons.close))]),
 if(account!=null)...[
 const Icon(Icons.account_circle,size:48),Text(account?.displayName??''),Text(account?.email??''),
 TextButton(onPressed:busy?null:()async{Navigator.pop(d);if(!cloudEnabled){await askCloudConsent();}else if(cloudStatus=='conflict'){await resolveCloudConflict();}else{await syncCloud();}},child:Text(cloudLabel())),
 
 TextButton(onPressed:busy||accountSwitching?null:()async{local(()=>busy=true);beginAccountSwitch();try{await persistLedger();if(!await syncBeforeSignOut())return;await FirebaseAuth.instance.signOut();try{await google.signOut();}catch(_){}if(d.mounted)Navigator.pop(d);}catch(_){showAccountError(tr('Hisobdan chiqishda xatolik','Sign-out failed','Ошибка выхода'));}finally{finishAccountSwitch();if(d.mounted)local(()=>busy=false);}},child:Text(tr('Hisobdan chiqish','Sign out','Выйти'))),TextButton(onPressed:busy?null:()async{local(()=>busy=true);try{await deleteMoliyaAccount(d);}finally{if(d.mounted)local(()=>busy=false);}},child:Text(tr('Moliya hisobini o‘chirish','Delete Moliya account','Удалить аккаунт Moliya'),style:TextStyle(color:red)))
 ]else...[
 Text(tr('Google bilan davom etsangiz, maqsadlar, daromad va xarajatlar Google hisobingizga bog‘langan Firebase bulutida avtomatik saqlanadi va tiklanadi. Hisobsiz rejimda ma’lumotlar faqat telefonda qoladi.','Continuing with Google automatically saves and restores goals, income and expenses in Firebase cloud linked to your account. Guest records stay on the phone.','При входе через Google цели, доходы и расходы автоматически сохраняются и восстанавливаются в Firebase. Гостевые записи остаются на телефоне.'),style:const TextStyle(color:Colors.grey)),
 const SizedBox(height:18),OutlinedButton(onPressed:busy?null:()async{
 local(()=>busy=true);beginAccountSwitch();
 try{await persistLedger();final user=await google.signIn();if(user==null)return;final auth=await user.authentication;final credential=await FirebaseAuth.instance.signInWithCredential(GoogleAuthProvider.credential(accessToken:auth.accessToken,idToken:auth.idToken));final uid=credential.user!.uid;if(!await widget.prefs.setBool(ledgerStore.key(uid,'cloudConsent'),true))throw StateError('Sync setting not saved');if(mounted)finishWelcome();if(d.mounted)Navigator.pop(d);}
 catch(_){showAccountError(tr('Kirish amalga oshmadi. Qayta urinib ko‘ring.','Sign-in failed. Please try again.','Не удалось войти. Попробуйте снова.'));}
 finally{finishAccountSwitch();if(d.mounted)local(()=>busy=false);}
 },child:Row(mainAxisAlignment:MainAxisAlignment.center,children:[if(busy)const SizedBox(width:20,height:20,child:CircularProgressIndicator(strokeWidth:2))else CustomPaint(size:const Size(23,23),painter:_IntroGoogle()),const SizedBox(width:12),Flexible(child:Text(tr('Google bilan davom etish','Continue with Google','Продолжить с Google')))])),
 if(!returning)TextButton(onPressed:busy?null:(){Navigator.pop(d);if(!welcomeDone)finishWelcome();},child:Text(tr('Hisobsiz davom etish','Continue without account','Продолжить без аккаунта')))
 ]
 ]))))])))) ]),transitionBuilder:(context,animation,secondaryAnimation,child)=>child); }
 int introDirection=1;
 Widget welcome(BuildContext c){
 final fg=Theme.of(c).colorScheme.onSurface;
 final titles=[tr('Pulingizni boshqaring','Manage your money','Управляйте деньгами'),tr('Xarajatlaringizni tahlil qiling','Understand your spending','Анализируйте расходы'),tr('Maqsadlaringizga erishing','Reach your goals','Достигайте целей')];
 final subtitles=[tr('Daromad, xarajat va umumiy balans bir joyda.','Income, expenses and balance in one place.','Доходы, расходы и баланс в одном месте.'),tr('Pul qayerga ketayotganini toifalar va foizlar orqali bilib oling.','See where your money goes with categories and percentages.','Узнайте, куда уходят деньги, по категориям и процентам.'),tr('Maqsad belgilang, pul yig‘ing va qancha mablag‘ qolganini kuzating.','Set a target, save money and track how much is left.','Поставьте цель, копите деньги и следите за остатком.')];
 return Scaffold(body:SafeArea(child:Padding(padding:const EdgeInsets.all(24),child:Column(children:[
 Row(children:[if(introIndex>0)IconButton(onPressed:()=>setState((){introDirection=-1;introIndex--;}),icon:const Icon(Icons.arrow_back)),const Spacer(),PopupMenuButton<int>(tooltip:tr('Til','Language','Язык'),onSelected:(i){setState(()=>lang=i);widget.prefs.setInt('introLang',i);},shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18)),itemBuilder:(_)=>List.generate(3,(i)=>PopupMenuItem(value:i,child:Row(children:[Text(['🇺🇿','🇬🇧','🇷🇺'][i]),const SizedBox(width:10),Expanded(child:Text(['O‘zbekcha','English','Русский'][i])),if(lang==i)Icon(Icons.check,size:18,color:green)]))),child:Padding(padding:const EdgeInsets.all(8),child:Row(children:[Text(['🇺🇿  UZ','🇬🇧  EN','🇷🇺  RU'][lang],style:const TextStyle(fontWeight:FontWeight.w600)),const Icon(Icons.keyboard_arrow_down,size:18)])))]),
 Expanded(child:Center(child:SingleChildScrollView(child:AnimatedSwitcher(duration:const Duration(milliseconds:450),switchInCurve:Curves.easeOutCubic,switchOutCurve:Curves.easeInCubic,transitionBuilder:(child,animation)=>_IntroSlide(key:child.key,animation:animation,index:int.parse((child.key as ValueKey<String>).value.split('-').first),currentIndex:()=>introIndex,direction:()=>introDirection,child:child),child:Column(key:ValueKey('$introIndex-$lang'),children:[
 Text('Moliya.',style:TextStyle(fontSize:48,fontWeight:FontWeight.w900,letterSpacing:-2,color:fg)),const SizedBox(height:20),introCard(c),
 const SizedBox(height:20),Text(titles[introIndex],textAlign:TextAlign.center,style:const TextStyle(fontSize:23,fontWeight:FontWeight.w800)),const SizedBox(height:8),Text(subtitles[introIndex],textAlign:TextAlign.center,style:const TextStyle(color:Colors.grey))
 ]))))),
 Row(mainAxisAlignment:MainAxisAlignment.center,children:List.generate(3,(i)=>AnimatedContainer(duration:const Duration(milliseconds:200),margin:const EdgeInsets.all(3),width:i==introIndex?22:6,height:6,decoration:BoxDecoration(color:i==introIndex?red:Colors.grey.withAlpha(90),borderRadius:BorderRadius.circular(8))))),
 const SizedBox(height:16),SizedBox(width:double.infinity,child:FilledButton(style:FilledButton.styleFrom(backgroundColor:fg,foregroundColor:Theme.of(c).scaffoldBackgroundColor),onPressed:()=>introIndex==2?loginSheet(c):setState((){introDirection=1;introIndex++;}),child:Text(introIndex==0?tr('Boshlaymiz →','Get started →','Начнём →'):introIndex==2?tr('Ro‘yxatdan o‘tish','Create account','Регистрация'):tr('Davom etish →','Continue →','Продолжить →'),style:const TextStyle(fontWeight:FontWeight.w700)))),
 if(introIndex==2)...[const SizedBox(height:8),SizedBox(width:double.infinity,child:OutlinedButton(onPressed:()=>loginSheet(c,returning:true),child:Text(tr('Kirish','Sign in','Войти'))))]else TextButton(onPressed:()=>loginSheet(c,returning:true),child:Text(tr('Kirish','Sign in','Войти'),style:TextStyle(color:red))),
 TextButton(onPressed:finishWelcome,child:Text(tr('Hisobsiz davom etish','Continue without account','Продолжить без аккаунта'),style:const TextStyle(color:Colors.grey,fontSize:12)))
 ]))));}
 Widget pill(Widget child)=>Container(padding:const EdgeInsets.symmetric(horizontal:16,vertical:12),decoration:BoxDecoration(color:Colors.grey.withAlpha(12),borderRadius:BorderRadius.circular(40),border:Border.all(color:Colors.grey.withAlpha(55))),child:child);
 Widget roundAction(IconData icon,VoidCallback tap)=>Padding(padding:const EdgeInsets.only(left:8),child:InkWell(customBorder:CircleBorder(),onTap:tap,child:Container(width:48,height:48,decoration:BoxDecoration(shape:BoxShape.circle,color:Colors.grey.withAlpha(12),border:Border.all(color:Colors.grey.withAlpha(55))),child:Icon(icon,size:23))));
 Future<void> choosePeriod(BuildContext c)async{final v=await showModalBottomSheet<int>(context:c,builder:(d)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:List.generate(4,(i)=>ListTile(title:Text([tr('Bugun','Today','Сегодня'),tr('Hafta','Week','Неделя'),tr('Oy','Month','Месяц'),tr('Yil','Year','Год')][i]),trailing:period==i?Icon(Icons.check):null,onTap:()=>Navigator.pop(d,i))))));if(v!=null)setState(()=>period=v);}
 bool showIncome=false;
 List<int> order=[0,1,2,3,4];
 List<int> hidden=[];
 bool addOpen=false;
 Widget sign(bool positive,{double size=30})=>Container(width:size,height:size,decoration:BoxDecoration(color:positive?green:red,shape:BoxShape.circle),child:Icon(positive?Icons.add:Icons.remove,color:Colors.white,size:size*.65));
 Widget panel(Widget child)=>Card(elevation:0,margin:const EdgeInsets.only(bottom:14),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(22)),child:Padding(padding:const EdgeInsets.all(18),child:child));
 Widget heading(String s)=>Padding(padding:const EdgeInsets.only(bottom:12,top:6),child:Text(s,style:TextStyle(fontSize:18,fontWeight:FontWeight.w600)));
 Widget tabs()=>Padding(padding:const EdgeInsets.only(bottom:16),child:Wrap(spacing:6,children:List.generate(4,(i)=>ChoiceChip(label:Text([tr('Bugun','Today','Сегодня'),tr('Hafta','Week','Неделя'),tr('Oy','Month','Месяц'),tr('Yil','Year','Год')][i]),selected:period==i,onSelected:(_)=>setState(()=>period=i)))));
 Widget metric(String label,num n,Color color)=>Expanded(child:panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label),SizedBox(height:8),Text(money(n),style:TextStyle(color:color,fontSize:16,fontWeight:FontWeight.w600))])));
 Widget categoryBars(BuildContext c,List<Map<String,dynamic>> a){
 final type=showIncome?'in':'out';
 final totals=<String,num>{};
 for(final t in a.where((t)=>t['type']==type)){
 final k=t['cat'] as String;totals[k]=(totals[k]??0)+(t['amount'] as num);
 }
 for(final k in (showIncome?['Ish','Savdo','Boshqa','Pul']:['Transport','Savdo','Oziq-ovqat','Uy','Boshqa'])){totals.putIfAbsent(k,()=>0);}
 final items=totals.entries.toList()..sort((a,b)=>b.value.compareTo(a.value));
 final max=items.fold<num>(1,(v,e)=>math.max(v,e.value));
 String short(num n)=>n>=1000000?'${(n/1000000).toStringAsFixed(n%1000000==0?0:1)}m':n>=1000?'${(n/1000).toStringAsFixed(n%1000==0?0:1)}k':n.toString();
 return SizedBox(height:190,child:ListView.separated(scrollDirection:Axis.horizontal,itemCount:items.length,separatorBuilder:(_,__)=>SizedBox(width:10),itemBuilder:(context,i){
 final e=items[i];final active=e.value>0;
 return Align(alignment:Alignment.bottomCenter,child:AnimatedContainer(duration:Duration(milliseconds:350),curve:Curves.easeOutCubic,width:82,height:54+136*(e.value/max),padding:const EdgeInsets.all(8),decoration:BoxDecoration(color:active?(showIncome?green:red):Colors.grey.withAlpha(35),borderRadius:BorderRadius.circular(20)),child:Column(mainAxisAlignment:MainAxisAlignment.end,children:[
 appEmoji(suggestionAsset(e.key),emoji(e.key),23),
 Text(short(e.value),style:TextStyle(fontSize:13,fontWeight:FontWeight.w800,color:active?Colors.white:Colors.grey),maxLines:1,overflow:TextOverflow.ellipsis)
 ])));
 }));
 }
 int get monthlyLimit=>ledgerLimits[currency]??0;
 num get monthlySpent{final now=DateTime.now();final start=day(DateTime(now.year,now.month));final end=day(now);return sum(tx.where((t)=>t['date'].compareTo(start)>=0&&t['date'].compareTo(end)<=0).toList(),'out');}
 Future<void> editLimit(BuildContext c)async{
 String value=monthlyLimit==0?'':grouped(monthlyLimit.toString());
 final result=await showDialog<int>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Oylik xarajat limiti','Monthly spending limit','Месячный лимит расходов')),content:TextFormField(initialValue:value,keyboardType:TextInputType.number,inputFormatters:[TextInputFormatter.withFunction((old,next){final v=grouped(next.text);return TextEditingValue(text:v,selection:TextSelection.collapsed(offset:v.length));})],decoration:InputDecoration(suffixText:currencyUnit,hintText:'0'),onChanged:(v)=>value=v),actions:[TextButton(onPressed:()=>Navigator.pop(d,0),child:Text(tr('O‘chirish','Disable','Отключить'))),TextButton(onPressed:()=>Navigator.pop(d),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:(){final n=parseAmount(value);if(n!=null&&n>0)Navigator.pop(d,n);},child:Text(tr('Saqlash','Save','Сохранить')))]));
 if(result!=null&&mounted)change(()=>ledgerLimits[currency]=result);
 }
 Widget limitCard(BuildContext c){final limit=monthlyLimit;final spent=monthlySpent;final ratio=limit>0?spent/limit:0.0;final color=ratio>=1?red:ratio>=.8?Colors.orange:green;return panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Expanded(child:Text(tr('Oylik xarajat limiti','Monthly spending limit','Месячный лимит расходов'),style:const TextStyle(fontWeight:FontWeight.w700))),IconButton(onPressed:()=>editLimit(c),icon:const Icon(Icons.edit_outlined,size:19))]),Text(money(spent)+' / '+money(limit)),const SizedBox(height:10),LinearProgressIndicator(value:ratio.clamp(0.0,1.0).toDouble(),color:color,backgroundColor:Colors.grey.withAlpha(40),borderRadius:BorderRadius.circular(8)),const SizedBox(height:8),Text((ratio*100).toStringAsFixed(0)+'% • '+(spent>limit?tr('Limitdan oshdi','Over limit','Лимит превышен'):tr('Qoldi','Remaining','Осталось'))+': '+money((limit-spent).abs()),style:TextStyle(color:color,fontSize:12))]));}
 List<Widget> content(BuildContext c){
 final a=filtered,inc=sum(a,'in'),out=sum(a,'out');
 if(page==0)return [
 SizedBox(height:12),
 Center(child:Row(mainAxisSize:MainAxisSize.min,children:[sign(sum(tx,'in')-sum(tx,'out')>=0,size:32),SizedBox(width:10),Flexible(child:TweenAnimationBuilder<double>(tween:Tween<double>(end:(sum(tx,'in')-sum(tx,'out')).abs().toDouble()),duration:Duration(milliseconds:450),builder:(_,v,__)=>Text(NumberFormat.decimalPattern('en_US').format(v.round()).replaceAll(',', ' '),style:TextStyle(fontSize:60,fontWeight:FontWeight.w900,letterSpacing:-2),maxLines:1,overflow:TextOverflow.ellipsis))),SizedBox(width:8),Text(currencyUnit,style:TextStyle(fontSize:20,color:Colors.grey))])),
 SizedBox(height:12),
 Center(child:pill(Row(mainAxisSize:MainAxisSize.min,children:List.generate(2,(i)=>GestureDetector(onTap:()=>setState(()=>showIncome=i==1),child:AnimatedContainer(duration:Duration(milliseconds:200),padding:const EdgeInsets.symmetric(horizontal:12,vertical:7),decoration:BoxDecoration(color:showIncome==(i==1)?Colors.grey.withAlpha(40):Colors.transparent,borderRadius:BorderRadius.circular(30)),child:Row(children:[sign(i==1,size:22),SizedBox(width:7),Text(NumberFormat.decimalPattern('en_US').format(i==1?inc:out).replaceAll(',', ' '),style:TextStyle(fontWeight:FontWeight.w600))]))))))),
 SizedBox(height:36),
 if(a.isEmpty) const _MoliyaWave() else
 categoryBars(c,a),
 SizedBox(height:36),
 if(a.isEmpty)Center(child:Column(children:[Container(width:68,height:68,decoration:BoxDecoration(shape:BoxShape.circle,color:Colors.grey.withAlpha(35)),child:Center(child:Text('📅',style:TextStyle(fontSize:32)))),SizedBox(height:14),Text(tr('Bu davrda operatsiya yo‘q','No transactions in this period','Нет операций за этот период'),style:TextStyle(color:Colors.grey,fontSize:15,fontWeight:FontWeight.w600)),SizedBox(height:8),TextButton(onPressed:()=>setState(()=>page=1),child:Text(tr('Tarixni ko‘rish','View history','Посмотреть историю')))]))else ...entries(c,a),
 ];
 if(page==1)return [panel(Column(children:[Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[IconButton(onPressed:()=>setState(()=>month=DateTime(month.year,month.month-1)),icon:Icon(Icons.chevron_left)),Text('${month.year} / ${month.month}'),IconButton(onPressed:()=>setState(()=>month=DateTime(month.year,month.month+1)),icon:Icon(Icons.chevron_right))]),GridView.count(crossAxisCount:7,shrinkWrap:true,physics:NeverScrollableScrollPhysics(),children:[...[tr('Du','Mon','Пн'),tr('Se','Tue','Вт'),tr('Ch','Wed','Ср'),tr('Pa','Thu','Чт'),tr('Ju','Fri','Пт'),tr('Sh','Sat','Сб'),tr('Ya','Sun','Вс')].map((x)=>Center(child:Text(x))),...List.generate(DateTime(month.year,month.month,1).weekday-1,(_)=>SizedBox()),...List.generate(DateTime(month.year,month.month+1,0).day,(i){final d=day(DateTime(month.year,month.month,i+1));return InkWell(onTap:()=>setState(()=>selected=selected==d?null:d),child:Container(decoration:BoxDecoration(color:selected==d?green:null,borderRadius:BorderRadius.circular(12)),child:Column(mainAxisAlignment:MainAxisAlignment.center,children:[Text('${i+1}'),if(d==day(DateTime.now()))Icon(Icons.circle,size:8,color:selected==d?Colors.white:green)])));})])])),if(selected!=null)...entries(c,tx.where((t)=>t['date']==selected).toList()) else ...[heading(tr('Barcha operatsiyalar','All transactions','Все операции')),...entries(c,tx)]];
 if(page==2)return [if(monthlyLimit>0)limitCard(c),...analysisContent(c)];
 if(page==3)return [FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:green),onPressed:()=>newGoal(c),icon:Icon(Icons.add),label:Text(tr('Yangi maqsad','New goal','Новая цель'))),SizedBox(height:16), ...goals.map((g)=>panel(Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Text(g['emoji'] as String? ?? emoji(g['name']),style:TextStyle(fontSize:28)),SizedBox(width:10),Expanded(child:Text(g['name'])),IconButton(onPressed:()async{if(await confirm(c))change(()=>goals.remove(g));},icon:Icon(Icons.delete_outline,size:19,color:red))]),Text(money(g['saved']),style:TextStyle(fontSize:23,color:green)),Text('${tr('Maqsad','Target','Цель')}: ${money(g['target'])}'),SizedBox(height:12),LinearProgressIndicator(value:(g['saved']/g['target']).clamp(0.0,1.0).toDouble(),color:green,backgroundColor:Colors.grey.withAlpha(40),borderRadius:BorderRadius.circular(8)),SizedBox(height:14),pill(Text('${tr('Qoldi','Remaining','Осталось')}: ${money((g['target']-g['saved']).clamp(0,g['target']))}',style:TextStyle(fontSize:12))),Row(children:[Expanded(child:TextButton(style:TextButton.styleFrom(foregroundColor:green),onPressed:()=>goalAmount(c,g,1),child:Text(tr('+ Qo‘shish','+ Add','+ Добавить')))),Expanded(child:TextButton(onPressed:()=>goalAmount(c,g,-1),child:Text(tr('− Ayirish','− Subtract','− Вычесть'))))])])))];
 return [heading(tr('Til','Language','Язык')),ListTile(leading:settingsIcon(c,'globe_with_meridians','🌐'),title:Text(['O‘zbekcha','English','Русский'][lang]),trailing:const Icon(Icons.chevron_right),onTap:()=>chooseLanguage(c)),ListTile(leading:settingsIcon(c,'currency_exchange','💵'),title:Text(tr('Valyuta','Currency','Валюта')),subtitle:Text(currencyName(currency)),trailing:Text(currency),onTap:()=>chooseCurrency(c)),ListTile(leading:settingsIcon(c,'money_bag','💰'),title:Text(tr('Oylik xarajat limiti','Monthly spending limit','Месячный лимит расходов')),subtitle:Text(monthlyLimit>0?money(monthlyLimit):tr('Belgilanmagan','Not set','Не установлен')),onTap:()=>editLimit(c)),ListTile(leading:settingsIcon(c,'label','🏷️'),title:Text(tr('Kategoriyalar','Categories','Категории')),onTap:()=>manageCategories(c)),heading(tr('Bildirishnomalar','Notifications','Уведомления')),SwitchListTile(secondary:const Icon(Icons.notifications_outlined),title:Text(tr('Kunlik eslatma','Daily reminder','Ежедневное напоминание')),value:reminderEnabled,onChanged:reminderBusy?null:(v)=>configureReminder(v,TimeOfDay(hour:reminderHour,minute:reminderMinute))),ListTile(title:Text(tr('Eslatma vaqti','Reminder time','Время напоминания')),trailing:Text('${reminderHour.toString().padLeft(2,'0')}:${reminderMinute.toString().padLeft(2,'0')}'),onTap:reminderBusy?null:()=>chooseReminderTime(c)),heading(tr('Hisob','Account','Аккаунт')),ListTile(leading:settingsIcon(c,'cloud','☁️'),title:Text(account==null?tr('Kirish','Sign in','Вход'):tr('Google hisobi','Google account','Аккаунт Google')),subtitle:Text(account==null?tr('Google hisobi','Google account','Аккаунт Google'):'${account?.email??""} • ${cloudLabel()}'),trailing:Icon(Icons.chevron_right),onTap:()=>loginSheet(c)),heading(tr('Xavfsizlik','Security','Безопасность')),ListTile(leading:settingsIcon(c,'locked','🔒'),title:Text(tr('PIN-kod','PIN code','PIN-код')),subtitle:Text(pin==null?tr('O‘chiq','Off','Выкл'):tr('Yoqilgan','On','Вкл')),onTap:()=>configurePin(c)),SwitchListTile(secondary:settingsIcon(c,'key','🔑'),title:Text(tr('Biometrik himoya','Biometric unlock','Биометрическая защита')),value:pin!=null&&biometricEnabled,onChanged:pin==null||pinBusy?null:(v)async{if(v){await biometricUnlock(c,setup:true);}else{await widget.prefs.setBool('biometric_enabled',false);if(mounted)setState((){});}}),ListTile(leading:settingsIcon(c,'locked','🔒'),title:Text(tr('Avtomatik qulflash','Auto lock','Автоблокировка')),subtitle:Text(lockLabel(lockMinutes)),onTap:()=>chooseLockDelay(c),trailing:const Icon(Icons.chevron_right)),if(pin!=null)ListTile(title:Text(tr('Kirish kodini faolsizlantirish','Disable passcode','Отключить код-пароль'),style:const TextStyle(color:Colors.redAccent)),onTap:()=>disablePin(c)),heading(tr('Ko‘rinish','Appearance','Внешний вид')),panel(Row(children:[Container(width:48,height:48,decoration:BoxDecoration(color:Colors.grey.withAlpha(25),shape:BoxShape.circle),child:Center(child:Text('🌗',style:TextStyle(fontSize:25)))),SizedBox(width:14),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(tr('Tungi rejim','Dark mode','Тёмная тема'),style:TextStyle(fontSize:16,fontWeight:FontWeight.w600)),Text(tr('Kechqurun ko‘zga yengil','Easy on the eyes at night','Комфортно для глаз вечером'),style:TextStyle(fontSize:12,color:Colors.grey))])),Switch(value:theme!=1,onChanged:(v){setState(()=>theme=v?0:1);unawaited(widget.prefs.setInt('device_theme',theme));},activeThumbColor:Colors.black,activeTrackColor:Colors.white)])),heading(tr('🗂️ Ma’lumotlar','🗂️ Data','🗂️ Данные')),ListTile(leading:settingsIcon(c,'speech_balloon','💬'),title:Text(tr('Fikr bildirish','Feedback','Обратная связь')),subtitle:Text(tr('Telegram orqali yozing','Contact via Telegram','Напишите в Telegram')),trailing:const Icon(Icons.chevron_right),onTap:()async{try{if(!await launchUrl(Uri.parse('https://t.me/rxmnf'),mode:LaunchMode.externalApplication))throw StateError('link');}catch(_){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Havola ochilmadi','Could not open link','Не удалось открыть ссылку'))));}}),ListTile(leading:settingsIcon(c,'shield','🛡️'),title:Text(tr('Maxfiylik siyosati','Privacy policy','Политика конфиденциальности')),onTap:()=>privacyPolicy(c)),panel(Column(children:[Text(tr('Hisobsiz yozuvlar telefonda, Google hisobidagi yozuvlar sinxronlanganda bulutda saqlanadi.','Guest records stay on this device; synced Google-account records are saved in the cloud.','Гостевые записи хранятся на устройстве; синхронизированные записи аккаунта Google — в облаке.')),TextButton(onPressed:()async{if(await confirm(c))change(()=>tx.clear());},child:Text(tr('Tarixni tozalash','Clear history','Очистить историю'),style:TextStyle(color:red)))]))];
 }

 Widget appEmoji(String asset,String glyph,double size)=>moliyaEmojiLoaded?Text(glyph,style:TextStyle(fontFamily:'MoliyaEmoji',fontSize:size,height:1.1)):Image.asset('assets/emoji/$asset.png',width:size,height:size,fit:BoxFit.contain,errorBuilder:(_,__,___)=>Text(glyph,style:TextStyle(fontSize:size)));
 final reminders=FlutterLocalNotificationsPlugin();
 bool reminderBusy=false;
 int get reminderHour=>widget.prefs.getInt('reminderHour')??20;
 int get reminderMinute=>widget.prefs.getInt('reminderMinute')??0;
 bool get reminderEnabled=>widget.prefs.getBool('reminderEnabled')??false;
 Future<void> configureReminder(bool enabled,TimeOfDay time,{bool interactive=true}) async {
 if(reminderBusy)return;
 setState(()=>reminderBusy=true);
 try {
 await reminders.initialize(const InitializationSettings(android:AndroidInitializationSettings('moliya_notification')));
 if(enabled){
 final android=reminders.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
 if(android==null)throw StateError('Android notifications unavailable');
 if(interactive){final allowed=await android.requestNotificationsPermission();if(allowed==false)throw StateError('Notification permission denied');}
 if(await android.canScheduleExactNotifications()!=true){
   if(!interactive)return;
   await android.requestExactAlarmsPermission();
 }
 if(await android.canScheduleExactNotifications()!=true)throw StateError('Exact alarm permission denied');
 if(!interactive&&widget.prefs.getBool('reminderExactMigrated')==true&&(await reminders.pendingNotificationRequests()).any((item)=>item.id==2000))return;
 tzdata.initializeTimeZones();
 final zoneName=await FlutterTimezone.getLocalTimezone();
 try{tz.setLocalLocation(tz.getLocation(zoneName));}
 catch(_){if(zoneName=='Asia/Tashkent'||zoneName=='Asia/Samarkand'||zoneName=='Asia/Tashkent Standard Time'){tz.setLocalLocation(tz.getLocation('Asia/Tashkent'));}else{rethrow;}}
 final now=tz.TZDateTime.now(tz.local);
 var next=tz.TZDateTime(tz.local,now.year,now.month,now.day,time.hour,time.minute);
 if(!next.isAfter(now))next=tz.TZDateTime(tz.local,now.year,now.month,now.day+1,time.hour,time.minute);
 await reminders.zonedSchedule(2000,tr('Bugun kuningiz qanday o‘tdi?','How was your day?','Как прошёл ваш день?'),tr('Bugungi daromad va xarajatlaringizni qayd etishni unutmang.','Remember to record your income and expenses.','Не забудьте записать доходы и расходы.'),next,const NotificationDetails(android:AndroidNotificationDetails('daily_reminder','Daily reminders',importance:Importance.defaultImportance)),androidScheduleMode:AndroidScheduleMode.exactAllowWhileIdle,matchDateTimeComponents:DateTimeComponents.time);
 final pending=await reminders.pendingNotificationRequests();
 if(!pending.any((item)=>item.id==2000))throw StateError('Reminder not scheduled');
 await widget.prefs.setBool('reminderExactMigrated',true);
 }else{await reminders.cancel(2000);await widget.prefs.remove('reminderExactMigrated');}
 await widget.prefs.setInt('reminderHour',time.hour);
 await widget.prefs.setInt('reminderMinute',time.minute);
 await widget.prefs.setBool('reminderEnabled',enabled);
 }catch(e){debugPrint('Reminder configuration failed: $e');recordDiagnostic(widget.prefs,'reminder');if(mounted&&interactive)reminderMessengerKey.currentState?.showSnackBar(SnackBar(content:Text(e is StateError && e.message=='Exact alarm permission denied'?tr('Aniq eslatma uchun telefon sozlamalarida Moliya’ga Alarmlar va eslatmalar ruxsatini bering.','Allow Alarms and reminders for Moliya in phone settings.','Разрешите будильники и напоминания для Moliya в настройках телефона.'):e is StateError && e.message=='Notification permission denied'?tr('Telefon sozlamalarida Moliya bildirishnomalariga ruxsat bering','Allow Moliya notifications in phone settings','Разрешите уведомления Moliya в настройках телефона'):tr('Bildirishnomani sozlab bo‘lmadi','Could not set reminder','Не удалось настроить напоминание'))));}
 finally{if(mounted)setState(()=>reminderBusy=false);}
 }
 Future<void> chooseReminderTime(BuildContext c)async{
 final time=await showTimePicker(context:c,initialTime:TimeOfDay(hour:reminderHour,minute:reminderMinute));
 if(time!=null&&mounted)await configureReminder(reminderEnabled,time);
 }
 Widget settingsIcon(BuildContext c,String asset,String fallback)=>Container(width:46,height:46,decoration:BoxDecoration(shape:BoxShape.circle,color:Theme.of(c).colorScheme.onSurface.withAlpha(12)),alignment:Alignment.center,child:moliyaEmojiLoaded?appEmoji(asset,fallback,28):Image.asset('assets/emoji/$asset.png',width:28,height:28,fit:BoxFit.contain,filterQuality:FilterQuality.high,errorBuilder:(_,__,___)=>Icon(switch(asset){'globe_with_meridians'=>Icons.language,'currency_exchange'=>Icons.currency_exchange,'money_bag'=>Icons.account_balance_wallet_outlined,'label'=>Icons.label_outline,'cloud'=>Icons.cloud_outlined,'locked'=>Icons.lock_outline,'key'=>Icons.fingerprint,'speech_balloon'=>Icons.chat_bubble_outline,'bar_chart'=>Icons.bar_chart,'outbox_tray'=>Icons.file_upload_outlined,'floppy_disk'=>Icons.save_outlined,'counterclockwise_arrows_button'=>Icons.sync,'shield'=>Icons.shield_outlined,_=>Icons.settings_outlined},size:26)));
 Future<void> diagnostics(BuildContext c)async{
 await showModalBottomSheet<void>(context:c,isScrollControlled:true,showDragHandle:true,builder:(d)=>StatefulBuilder(builder:(d,local){final events=widget.prefs.getStringList('diagnostic_events')??[];return SafeArea(child:SizedBox(height:MediaQuery.of(d).size.height*.65,child:ListView(padding:const EdgeInsets.all(20),children:[Text(tr('Diagnostika','Diagnostics','Диагностика'),style:const TextStyle(fontSize:23,fontWeight:FontWeight.w800)),Text(tr('Faqat xato turi va vaqti telefonda saqlanadi.','Only error source and time are stored on the phone.','На телефоне сохраняются только источник и время ошибки.')),const SizedBox(height:12),Text(tr('Qaydlar','Events','События')+': '+events.length.toString()),for(final raw in events.reversed)Builder(builder:(_){try{final e=jsonDecode(raw);return ListTile(dense:true,leading:const Icon(Icons.error_outline),title:Text(e['source']=='flutter'?'Flutter':e['source']=='async'?'Async':tr('Ilova','App','Приложение')),subtitle:Text(e['time'].toString()));}catch(_){return const SizedBox.shrink();}}),TextButton(onPressed:events.isEmpty?null:()async{await widget.prefs.remove('diagnostic_events');if(d.mounted)local((){});},child:Text(tr('Qaydlarni tozalash','Clear events','Очистить события')))])));}));
 }
 Future<void> privacyPolicy(BuildContext c)async{
 final sections=[
 (tr('Ma’lumotlar','Data','Данные'),tr('Operatsiyalar va maqsadlar har bir Google hisobi yoki hisobsiz rejim uchun telefonda alohida saqlanadi. Google orqali kirishda Firebase Authentication hisob identifikatori, ism va elektron pochtani qayta ishlaydi.','Transactions and goals are stored separately on your phone for each Google account and guest mode. Google sign-in uses Firebase Authentication to process account ID, name and email.','Операции и цели хранятся на телефоне отдельно для каждого аккаунта Google и гостевого режима. При входе Firebase Authentication обрабатывает идентификатор, имя и электронную почту.')),
 (tr('Bulut','Cloud','Облако'),tr('Rozilik berilganda Google hisobidagi operatsiyalar, maqsadlar va moliyaviy sozlamalar Firebase Firestore’da saqlanadi va boshqa telefonga tiklanadi. Hisobsiz yozuvlar, PIN va biometrik ma’lumotlar yuborilmaydi. Hisobdan chiqish bulut nusxasini o‘chirmaydi; Moliya hisobini o‘chirish bulutdagi nusxani ham o‘chiradi.','With consent, Google-account transactions, goals and financial settings are stored in Firebase Firestore for restore on other phones. Guest records, PINs and biometrics are not uploaded. Signing out does not delete the cloud copy; deleting the Moliya account removes it.','При согласии операции, цели и финансовые настройки аккаунта Google хранятся в Firebase Firestore для восстановления на других телефонах. Гостевые записи, PIN и биометрия не отправляются. Выход из аккаунта не удаляет облачную копию; удаление аккаунта Moliya удаляет её.')),
 (tr('Himoya','Security','Защита'),tr('PIN himoyalangan xotirada saqlanadi. Biometrik tekshiruv Android orqali bajariladi; ilova barmoq izi tasvirini olmaydi. PIN ilovaga kirishni cheklaydi, lekin barcha moliyaviy fayllarni shifrlamaydi.','PIN is stored using secure storage. Android performs biometric checks; the app does not receive fingerprint images. PIN limits app access but does not encrypt all financial files.','PIN хранится в защищённом хранилище. Биометрию проверяет Android; приложение не получает изображения отпечатков. PIN ограничивает доступ, но не шифрует все финансовые файлы.')),
 (tr('Zaxira va eksport','Backup and export','Копии и экспорт'),tr('Nusxalangan ma’lumotlar shifrlanmagan bo‘lishi mumkin. Ularni xavfsiz joyda saqlang.','Copied data may be unencrypted. Store it securely.','Скопированные данные могут быть незашифрованными. Храните их безопасно.')),
 (tr('O‘chirish','Deletion','Удаление'),tr('Sozlamalardagi hisob bo‘limidan Moliya hisobini o‘chirish mumkin. Tashqi nusxalar va Google hisobining o‘zi o‘chirilmaydi.','Delete your Moliya account from account settings. External copies and your Google account are not deleted.','Аккаунт Moliya можно удалить в настройках аккаунта. Внешние копии и сам аккаунт Google не удаляются.')),
 (tr('Xizmatlar','Services','Сервисы'),tr('Google va Firebase xizmatlari o‘z maxfiylik shartlariga ega: https://policies.google.com/privacy','Google and Firebase services have their own privacy terms: https://policies.google.com/privacy','У Google и Firebase собственные условия конфиденциальности: https://policies.google.com/privacy'))
 ];
 await showModalBottomSheet<void>(context:c,isScrollControlled:true,showDragHandle:true,builder:(d)=>SafeArea(child:SizedBox(height:MediaQuery.of(d).size.height*.78,child:ListView(padding:const EdgeInsets.all(20),children:[Text(tr('Maxfiylik siyosati','Privacy policy','Политика конфиденциальности'),style:const TextStyle(fontSize:23,fontWeight:FontWeight.w800)),Text(tr('Nashrdan oldingi loyiha','Pre-release draft','Предварительный проект'),style:const TextStyle(color:Colors.grey)),for(final section in sections)...[const SizedBox(height:18),Text(section.$1,style:const TextStyle(fontWeight:FontWeight.w700)),const SizedBox(height:6),Text(section.$2)]]))));
 }
 Future<void> backupData(BuildContext c)async{
 final ok=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Zaxira nusxasi','Backup','Резервная копия')),content:Text(tr('Nusxada shaxsiy moliyaviy ma’lumotlar bor. Bu shifrlanmagan matn. Uni faqat xavfsiz joyda saqlang.','The backup contains private financial data in unencrypted text. Store it securely.','Копия содержит личные финансовые данные без шифрования. Храните её безопасно.')),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Nusxalash','Copy','Копировать')))]));
 if(ok!=true||!c.mounted)return;
 await Clipboard.setData(ClipboardData(text:jsonEncode({'format':'moliya-backup-v2','currency':currency,'tx':tx,'goals':goals})));
 if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Zaxira nusxalandi','Backup copied','Копия создана'))));
 }
 Future<void> restoreData(BuildContext c)async{
 try{
 final raw=(await Clipboard.getData(Clipboard.kTextPlain))?.text;
 if(raw==null||raw.length>10000000)throw const FormatException();
 final d=jsonDecode(raw);
 if(d is! Map||!['moliya-backup-v1','moliya-backup-v2'].contains(d['format']))throw const FormatException();
 final code=d['format']=='moliya-backup-v1'?'UZS':d['currency'];
 if(code is! String||!currencyCodes.contains(code))throw const FormatException();
 final a=List<Map<String,dynamic>>.from(d['tx']);
 final b=List<Map<String,dynamic>>.from(d['goals']);
 for(final t in a){if(t['amount'] is! num||!t['amount'].isFinite||t['amount']<=0||!['in','out'].contains(t['type'])||t['date'] is! String||DateTime.tryParse(t['date'])==null||t['cat'] is! String||(t['note']!=null&&t['note'] is! String))throw const FormatException();}
 for(final g in b){if(g['name'] is! String||g['target'] is! num||!g['target'].isFinite||g['target']<=0||g['saved'] is! num||!g['saved'].isFinite||g['saved']<0||g['emoji'] is! String)throw const FormatException();}
 if(!c.mounted)return;
 final ok=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Zaxirani tiklash','Restore backup','Восстановить копию')),content:Text(tr('Hozirgi operatsiyalar va maqsadlar almashtiriladi.','Current transactions and goals will be replaced.','Текущие операции и цели будут заменены.')+'\n'+code+' • '+a.length.toString()+' / '+b.length.toString()),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Tiklash','Restore','Восстановить')))]));
 if(ok==true&&mounted){change((){tx=a;goals=b;currency=code;});if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Zaxira tiklandi','Backup restored','Копия восстановлена'))));}
 }catch(_){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Zaxira formati noto‘g‘ri','Invalid backup format','Неверный формат копии'))));}
 }
 Future<void> exportData(BuildContext c)async{
 final format=await showModalBottomSheet<String>(context:c,showDragHandle:true,builder:(d)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[ListTile(leading:const Icon(Icons.description_outlined),title:const Text('CSV (.csv)'),onTap:()=>Navigator.pop(d,'csv')),ListTile(leading:const Icon(Icons.table_chart_outlined),title:const Text('Excel (.xlsx)'),onTap:()=>Navigator.pop(d,'xlsx'))])));
 if(format==null||!c.mounted)return;
 final ok=await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('Hisobotni eksport qilish','Export report','Экспорт отчёта')),content:Text(tr('Faylda shaxsiy moliyaviy ma’lumotlar mavjud. Faqat ishonchli joyga yuboring.','The file contains private financial data. Share only with trusted destinations.','Файл содержит личные финансовые данные. Отправляйте только в доверенные места.')),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),TextButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('Eksport','Export','Экспорт')))]));
 if(ok!=true||!c.mounted)return;
 try{
 final rows=<List<dynamic>>[[tr('Sana','Date','Дата'),tr('Tur','Type','Тип'),tr('Kategoriya','Category','Категория'),tr('Summa','Amount','Сумма'),tr('Valyuta','Currency','Валюта'),tr('Izoh','Note','Заметка')],...tx.map((t)=>[t['date'],t['type']=='in'?tr('Daromad','Income','Доход'):tr('Xarajat','Expense','Расход'),categoryName(t['cat'] as String),t['amount'],currency,t['note']??''])];
 Uint8List bytes;String mime;
 if(format=='csv'){
 String cell(dynamic v){var t=v.toString();if(v is String&&RegExp(r'^[\s]*[=+@-]').hasMatch(t))t="'"+t;return '"'+t.replaceAll('"','""')+'"';}
 bytes=Uint8List.fromList([239,187,191,...utf8.encode(rows.map((r)=>r.map(cell).join(',')).join('\r\n'))]);mime='text/csv';
 }else{
 final book=xls.Excel.createExcel();final sheet=book['Sheet1'];
 for(final row in rows){sheet.appendRow(row.map<xls.CellValue>((v)=>v is int?xls.IntCellValue(v):v is num?xls.DoubleCellValue(v.toDouble()):xls.TextCellValue(v.toString())).toList());}
 final data=book.save();if(data==null)throw StateError('export');bytes=Uint8List.fromList(data);mime='application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
 }
 final name='Moliya-${day(DateTime.now())}.$format';
 await Share.shareXFiles([XFile.fromData(bytes,mimeType:mime)],fileNameOverrides:[name]);
 }catch(_){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text(tr('Eksport amalga oshmadi','Export failed','Ошибка экспорта'))));}
 }
 Future<void> configureAnalysis(BuildContext c)async{
 final labels=[tr('Kategoriyalar','Categories','Категории'),tr('Xulosa','Summary','Сводка'),tr('Xarajatlar sur’ati','Spending trend','Динамика расходов'),tr('Kunlik xarajatlar','Daily expenses','Расходы по дням'),tr('Oylik xarajatlar','Monthly expenses','Расходы по месяцам')];
 final notes=[tr('Pulingiz qayerga ketyapti','Where your money goes','Куда уходят деньги'),tr('Kunlik o‘rtacha va o‘zgarish','Daily average and change','Среднее за день и изменения'),tr('Shu oy va o‘tgan oy','This and last month','Этот и прошлый месяц'),tr('Oyning har bir kuni','Each day of the month','Каждый день месяца'),tr('So‘nggi 6 oyingiz','Last 6 months','Последние 6 месяцев')];
 final analysisGlyphs=['🏷️','📋','📈','📊','🗓️'];final analysisAssets=['label','package','bar_chart','bar_chart','bar_chart'];
 await showModalBottomSheet(context:c,showDragHandle:true,isScrollControlled:true,sheetAnimationStyle:AnimationStyle(duration:Duration(milliseconds:400),reverseDuration:Duration(milliseconds:350)),builder:(d)=>StatefulBuilder(builder:(d,local)=>SafeArea(child:Padding(padding:const EdgeInsets.fromLTRB(18,0,18,20),child:Column(mainAxisSize:MainAxisSize.min,children:[
 Row(children:[Expanded(child:Text(tr('Tahlilni sozlash','Customize analysis','Настроить анализ'),style:TextStyle(fontSize:21,fontWeight:FontWeight.w800))),IconButton.filledTonal(onPressed:()=>Navigator.pop(d),icon:Icon(Icons.close))]),
 SizedBox(height:14),
 ReorderableListView(shrinkWrap:true,physics:NeverScrollableScrollPhysics(),buildDefaultDragHandles:false,onReorder:(a,b)=>local(()=>change((){if(b>a)b--;order.insert(b,order.removeAt(a));})),children:[for(final k in order) Padding(key:ValueKey(k),padding:const EdgeInsets.symmetric(vertical:9),child:Row(children:[ReorderableDragStartListener(index:order.indexOf(k),child:Padding(padding:EdgeInsets.all(8),child:Icon(Icons.drag_handle,color:Colors.grey,size:19))),Container(width:44,height:44,decoration:BoxDecoration(color:Colors.grey.withAlpha(25),shape:BoxShape.circle),alignment:Alignment.center,child:appEmoji(analysisAssets[k],analysisGlyphs[k],25)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(labels[k],style:TextStyle(fontSize:15,fontWeight:FontWeight.w600)),Text(notes[k],style:TextStyle(fontSize:11,color:Colors.grey))])),Checkbox(shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(8)),activeColor:Theme.of(d).colorScheme.onSurface,checkColor:Theme.of(d).colorScheme.surface,value:!hidden.contains(k),onChanged:(v)=>local(()=>change((){if(v==true){hidden.remove(k);}else{hidden.add(k);}})))]))]),
 SizedBox(height:14),Text(tr('Tartibni o‘zgartirish uchun bosib turib suring.','Hold and drag to reorder.','Удерживайте и перетаскивайте для сортировки.'),style:TextStyle(fontSize:11,color:Colors.grey))
 ])))));
 }
 List<Widget> analysisContent(BuildContext c){
 final now=DateTime.now(),today=DateTime(DateTime.now().year,DateTime.now().month,DateTime.now().day);
 final start=[today,today.subtract(Duration(days:today.weekday-1)),DateTime(now.year,now.month),DateTime(now.year)][period];
 final days=today.difference(start).inDays+1;
 final a=filtered.where((t)=>t['type']=='out').toList(),total=sum(a,'out');
 final cats=<String,num>{};for(final t in a){final k=t['cat'] as String;cats[k]=(cats[k]??0)+(t['amount'] as num);}
 final entries=cats.entries.toList()..sort((a,b)=>b.value.compareTo(a.value));
 final palette=[Color(0xfff5a65b),Color(0xffa78bca),Color(0xff64b99a),Color(0xffd47788)];
 final colors=entries.isEmpty?[Colors.grey]:entries.map((e)=>e.key=='Boshqa'?Color(0xffa0a4a8):e.key=='Transport'?Color(0xff568fd0):palette[e.key.codeUnits.fold<int>(0,(a,b)=>a+b)%palette.length]).toList();
 final month=DateTime(now.year,now.month),prev=DateTime(now.year,now.month-1);
 final count=DateTime(now.year,now.month+1,0).day;
 List<num> monthValues(DateTime m)=>List<num>.generate(DateTime(m.year,m.month+1,0).day,(i)=>sum(tx.where((t)=>t['date']==day(DateTime(m.year,m.month,i+1))).toList(),'out'));
 final daily=monthValues(month),previous=monthValues(prev);
 List<num> cumulative(List<num> v){num r=0;return v.map((n)=>r+=n).toList();}
 final months=List.generate(6,(i)=>DateTime(now.year,now.month-5+i));
 final monthly=months.map((m)=>monthValues(m).fold<num>(0,(a,b)=>a+b)).toList();
 final fg=Theme.of(c).colorScheme.onSurface;
 final names=monthNames;
 Widget chart(String title,List<num> v,int mode)=>_DetailChart(title:title,values:v,previous:mode==1?cumulative(previous):const [],mode:mode,labels:mode==3?months.map((m)=>names[m.month-1]).toList():List.generate(count,(i)=>'${i+1}'),dates:mode==3?months.map((m)=>names[m.month-1]).toList():List.generate(count,(i)=>dateLabel(day(DateTime(now.year,now.month,i+1)))),foreground:fg,legend:names[now.month-1],previousLegend:names[prev.month-1],averageLabel:tr('o‘rt.','avg.','сред.'),trendHint:tr('Tendensiyalar ikkinchi oyingizdan keyin chiqadi.','Trends appear after your second month.','Тенденции появятся после второго месяца.'));
 final income=sum(filtered,'in');
 final blocks=<Widget>[
 Column(children:[SizedBox(height:245,child:Stack(alignment:Alignment.center,children:[SizedBox(width:220,height:220,child:CustomPaint(painter:_StatsPainter(entries.map((e)=>e.value).toList(),colors,0))),Column(mainAxisSize:MainAxisSize.min,children:[Text(tr('Jami xarajat','Total expenses','Всего расходов'),style:TextStyle(fontSize:12,color:Colors.grey)),Text(grouped(total.round().toString()),style:TextStyle(fontSize:30,fontWeight:FontWeight.w900)),Text(currencyUnit,style:TextStyle(color:Colors.grey))])])),for(int i=0;i<entries.length;i++) Container(margin:const EdgeInsets.only(bottom:8),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:Theme.of(c).cardColor,borderRadius:BorderRadius.circular(20),border:Border.all(color:Colors.grey.withAlpha(45))),child:Row(children:[Icon(Icons.circle,size:10,color:colors[i%colors.length]),SizedBox(width:10),CircleAvatar(backgroundColor:Colors.grey.withAlpha(30),radius:23,child:appEmoji(suggestionAsset(entries[i].key),emoji(entries[i].key),28)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(categoryName(entries[i].key),style:TextStyle(fontSize:15,fontWeight:FontWeight.w700)),Text('${money(entries[i].value)} · ${(entries[i].value/total*100).toStringAsFixed(1)}%',style:TextStyle(fontSize:12,color:Colors.grey))]))]))]),
 Container(margin:const EdgeInsets.only(bottom:14),padding:const EdgeInsets.symmetric(horizontal:16,vertical:12),decoration:BoxDecoration(color:Theme.of(c).cardColor,borderRadius:BorderRadius.circular(20),border:Border.all(color:Colors.grey.withAlpha(45))),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(tr('Kunlik o‘rtacha','Daily average','Среднее за день'),style:TextStyle(fontSize:11,color:Colors.grey)),const SizedBox(height:5),Text(money((total/days).round()),style:TextStyle(fontSize:18,fontWeight:FontWeight.w900)),const SizedBox(height:10),Row(children:[Expanded(child:Text(tr('Daromadga nisbatan xarajat','Expenses relative to income','Расходы относительно доходов'),style:TextStyle(fontSize:11,color:Colors.grey))),Text(income>0?'${(total/income*100).toStringAsFixed(1)}%':'—',style:TextStyle(color:red,fontWeight:FontWeight.w700))]) ])),
 chart(tr('Xarajatlar sur’ati','Spending trend','Динамика расходов'),cumulative(daily),1),chart(tr('Kunlik xarajatlar','Daily expenses','Расходы по дням'),daily,2),chart(tr('Oylik xarajatlar','Monthly expenses','Расходы по месяцам'),monthly,3)];
 return [Text(tr('Tahlil','Analysis','Анализ'),style:TextStyle(fontSize:30,fontWeight:FontWeight.w900)),Text([tr('Bugungi xarajatlar tahlili','Today’s spending','Расходы за сегодня'),tr('Haftalik xarajatlar tahlili','Weekly spending','Расходы за неделю'),tr('Oylik xarajatlar tahlili','Monthly spending','Расходы за месяц'),tr('Yillik xarajatlar tahlili','Yearly spending','Расходы за год')][period],style:TextStyle(color:Colors.grey,fontSize:13)),SizedBox(height:12),for(final k in order) AnimatedSize(duration:Duration(milliseconds:300),child:hidden.contains(k)?SizedBox(width:double.infinity):blocks[k]),TextButton.icon(style:TextButton.styleFrom(foregroundColor:Colors.grey),onPressed:()=>configureAnalysis(c),icon:Icon(Icons.tune),label:Text(tr('Sozlash','Customize','Настроить')))];
 }
 String dateLabel(String value){
 final d=DateTime.parse(value);
 return '${weekNames[d.weekday-1]}, ${d.day} ${monthNames[d.month-1]}${d.year==DateTime.now().year?'':' ${d.year}'}';
 }
 List<Widget> entries(BuildContext c,List<Map<String,dynamic>> list){
 if(list.isEmpty)return [panel(Center(child:Text(tr('Hozircha operatsiyalar yo‘q','No transactions yet','Пока нет операций'))))];
 final a=[...list]..sort((x,y)=>y['date'].compareTo(x['date']));
 final groups=<String,List<Map<String,dynamic>>>{};
 for(final t in a){groups.putIfAbsent(t['date'] as String,()=>[]).add(t);}
 return [
 for(final group in groups.entries)...[
 Padding(padding:const EdgeInsets.fromLTRB(4,12,4,10),child:Row(children:[
 Container(padding:const EdgeInsets.symmetric(horizontal:12,vertical:6),decoration:BoxDecoration(color:Colors.grey.withAlpha(35),borderRadius:BorderRadius.circular(30)),child:Text(dateLabel(group.key),style:TextStyle(fontSize:12,fontWeight:FontWeight.w600,color:Colors.grey))),
 SizedBox(width:8),Expanded(child:Text('${sum(group.value,'in')-sum(group.value,'out')>=0?'+':'−'}${money((sum(group.value,'in')-sum(group.value,'out')).abs())}',textAlign:TextAlign.end,style:TextStyle(fontSize:12,fontWeight:FontWeight.w600,color:Colors.grey)))
 ])),
 for(final t in group.value) Container(margin:const EdgeInsets.only(bottom:10),decoration:BoxDecoration(color:Theme.of(c).cardColor,borderRadius:BorderRadius.circular(24),border:Border.all(color:Colors.grey.withAlpha(48))),child:InkWell(borderRadius:BorderRadius.circular(24),onTap:()=>editTx(c,t),onLongPress:()async{if(await confirm(c))change(()=>tx.remove(t));},child:Padding(padding:const EdgeInsets.symmetric(horizontal:14,vertical:14),child:Row(children:[
 CircleAvatar(radius:23,backgroundColor:Colors.grey.withAlpha(75),child:Text(emoji(t['cat']),style:TextStyle(fontSize:25))),SizedBox(width:12),
 Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(categoryName(t['cat']),style:TextStyle(fontSize:15,fontWeight:FontWeight.w700)),Text(t['type']=='in'?tr('Daromad','Income','Доход'):tr('Xarajat','Expense','Расход'),style:TextStyle(fontSize:12,color:Colors.grey)),if((t['note']??'').isNotEmpty)Container(margin:const EdgeInsets.only(top:4),padding:const EdgeInsets.symmetric(horizontal:9,vertical:3),decoration:BoxDecoration(color:Colors.grey.withAlpha(35),borderRadius:BorderRadius.circular(20)),child:Text(t['note'],style:TextStyle(fontSize:11,color:Colors.grey)))])),
 SizedBox(width:8),Container(constraints:BoxConstraints(maxWidth:150),padding:const EdgeInsets.symmetric(horizontal:12,vertical:8),decoration:BoxDecoration(color:Colors.grey.withAlpha(25),borderRadius:BorderRadius.circular(30)),child:Text('${t['type']=='in'?'+':'−'} ${NumberFormat.decimalPattern('en_US').format(t['amount']).replaceAll(',', ' ')}',textAlign:TextAlign.end,style:TextStyle(color:t['type']=='in'?green:red,fontWeight:FontWeight.w700,fontSize:14)))
 ])))),
 SizedBox(height:12)
 ]
 ];
 }
 Future<bool> confirm(BuildContext c)async=>await showDialog<bool>(context:c,builder:(d)=>AlertDialog(title:Text(tr('O‘chirishni tasdiqlang','Confirm deletion','Подтвердите удаление')),content:Text(tr('Bu amalni qaytarib bo‘lmaydi.','This action cannot be undone.','Это действие нельзя отменить.')),actions:[TextButton(onPressed:()=>Navigator.pop(d,false),child:Text(tr('Bekor qilish','Cancel','Отмена'))),FilledButton(onPressed:()=>Navigator.pop(d,true),child:Text(tr('O‘chirish','Delete','Удалить')))]))??false;
 String suggestionAsset(String k)=>{'Ish':'briefcase','Oziq-ovqat':'hamburger','Transport':'taxi','Savdo':'shopping_cart','Ta’lim':'books','Uy':'house','Boshqa':'package','Sozlamalar':'gear','Pul':'money_with_wings'}[k]??'package';
 Future<void> editTx(BuildContext c,[Map<String,dynamic>? old,String? initialType])async{
 final amount=TextEditingController(text:grouped(old?['amount']?.toString()??'')),cat=TextEditingController(text:categoryName(old?['cat']??'Ish')),note=TextEditingController(text:old?['note']??'');bool suggestions=false;String type=old?['type']??initialType??'in';DateTime date=DateTime.tryParse(old?['date']??'')??DateTime.now();
 await showModalBottomSheet(context:c,isScrollControlled:true,useSafeArea:true,backgroundColor:Colors.transparent,barrierColor:Colors.black54,builder:(d)=>BackdropFilter(filter:ImageFilter.blur(sigmaX:6,sigmaY:6),child:SafeArea(top:false,child:Material(color:Theme.of(d).cardColor,borderRadius:BorderRadius.circular(28),clipBehavior:Clip.antiAlias,child:StatefulBuilder(builder:(d,local)=>Padding(padding:EdgeInsets.fromLTRB(16,12,16,MediaQuery.of(d).viewInsets.bottom+16),child:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[Container(width:32,height:4,margin:const EdgeInsets.only(bottom:12),decoration:BoxDecoration(color:Colors.grey.withAlpha(100),borderRadius:BorderRadius.circular(4))),heading(old!=null?tr('Tahrirlash','Edit','Редактировать'):initialType=='in'?tr('Daromad qo‘shish','Add income','Добавить доход'):initialType=='out'?tr('Xarajat qo‘shish','Add expense','Добавить расход'):tr('Operatsiya qo‘shish','Add transaction','Добавить операцию')),if(initialType==null)Row(children:List.generate(2,(i){final k=i==0?'in':'out';final color=i==0?green:red;return Expanded(child:Padding(padding:const EdgeInsets.all(4),child:InkWell(borderRadius:BorderRadius.circular(18),onTap:()=>local(()=>type=k),child:AnimatedContainer(duration:Duration(milliseconds:180),height:58,decoration:BoxDecoration(color:color.withAlpha(type==k?65:12),borderRadius:BorderRadius.circular(18),border:Border.all(color:color.withAlpha(type==k?255:65))),child:Row(mainAxisAlignment:MainAxisAlignment.center,children:[Icon(i==0?Icons.add_circle_outline:Icons.remove_circle_outline,color:color),SizedBox(width:6),Text(i==0?tr('Daromad','Income','Доход'):tr('Xarajat','Expense','Расход'),style:TextStyle(color:color,fontWeight:FontWeight.w600,fontSize:15))])))));})),Center(child:ValueListenableBuilder<TextEditingValue>(valueListenable:amount,builder:(context,value,_)=>Row(mainAxisSize:MainAxisSize.min,mainAxisAlignment:MainAxisAlignment.center,children:[Flexible(child:IntrinsicWidth(child:TextField(controller:amount,textAlign:TextAlign.center,keyboardType:TextInputType.number,inputFormatters:[TextInputFormatter.withFunction((old,next){final v=grouped(next.text);return TextEditingValue(text:v,selection:TextSelection.collapsed(offset:v.length));})],style:const TextStyle(fontSize:36,fontWeight:FontWeight.w800),decoration:InputDecoration(hintText:'0',isDense:true,contentPadding:const EdgeInsets.symmetric(vertical:12,horizontal:4),border:InputBorder.none,enabledBorder:InputBorder.none,focusedBorder:InputBorder.none)))),const SizedBox(width:6),Text(currencyUnit,style:TextStyle(fontSize:19,color:Theme.of(context).colorScheme.onSurface.withAlpha(160)))]))),Align(alignment:Alignment.center,child:Wrap(spacing:8,runSpacing:0,children:(currency=='UZS'?[10000,50000]:currency=='RUB'||currency=='KZT'?[100,500]:[10,50]).map((n)=>ActionChip(visualDensity:VisualDensity.compact,label:Text('${NumberFormat.decimalPattern('en_US').format(n).replaceAll(',', ' ')} ${currencyUnit}',style:TextStyle(fontSize:11)),onPressed:()=>local(()=>amount.text=grouped(n.toString())))).toList())),TextField(controller:cat,decoration:InputDecoration(prefixIcon:const Icon(Icons.category_outlined,size:20),hintText:tr('Toifa','Category','Категория'),filled:true,fillColor:Colors.grey.withAlpha(22),border:OutlineInputBorder(borderRadius:BorderRadius.circular(16),borderSide:BorderSide.none),enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(16),borderSide:BorderSide.none),isDense:true)),Align(alignment:Alignment.centerLeft,child:TextButton.icon(style:TextButton.styleFrom(foregroundColor:Theme.of(d).colorScheme.onSurface.withAlpha(180)),onPressed:()=>local(()=>suggestions=!suggestions),icon:Icon(suggestions?Icons.expand_less:Icons.expand_more),label:Text(tr('Tavsiyalar','Suggestions','Рекомендации')))),AnimatedSize(duration:Duration(milliseconds:200),child:suggestions?Wrap(spacing:5,runSpacing:2,children:allCategories.where((k)=>!hiddenCategories.contains(k)).map((k)=>ActionChip(visualDensity:VisualDensity.compact,avatar:appEmoji(suggestionAsset(k),emoji(k),20),label:Text(categoryName(k),style:TextStyle(fontSize:11)),onPressed:()=>local((){cat.text=categoryName(k);suggestions=false;}))).toList()):const SizedBox.shrink()),TextField(controller:note,decoration:InputDecoration(prefixIcon:const Icon(Icons.notes_rounded,size:20),hintText:tr('Izoh','Note','Заметка'),filled:true,fillColor:Colors.grey.withAlpha(22),border:OutlineInputBorder(borderRadius:BorderRadius.circular(16),borderSide:BorderSide.none),enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(16),borderSide:BorderSide.none),isDense:true)),TextButton.icon(onPressed:()async{final picked=await showDatePicker(context:d,initialDate:date,firstDate:DateTime(2000),lastDate:DateTime(2100));if(picked!=null)local(()=>date=picked);},icon:Icon(Icons.calendar_today),style:TextButton.styleFrom(foregroundColor:Theme.of(d).colorScheme.onSurface.withAlpha(180)),label:Text(dateLabel(day(date)))),FilledButton(style:FilledButton.styleFrom(backgroundColor:type=='in'?green:red,minimumSize:const Size(140,44),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16))),onPressed:(){final n=parseAmount(amount.text);if(n==null||n<=0||cat.text.trim().isEmpty)return;change((){if(old!=null)tx.remove(old);tx.add({'id':old?['id']??recordId(),'type':type,'amount':n,'cat':categoryKey(cat.text.trim()),'note':note.text,'date':day(date)});});Navigator.pop(d);},child:Text(tr('Saqlash','Save','Сохранить')))]))))))));
 amount.dispose();cat.dispose();note.dispose();
 }
 Widget field(TextEditingController t,String label,{bool numeric=false})=>Padding(padding:const EdgeInsets.symmetric(vertical:4),child:TextField(controller:t,keyboardType:numeric?TextInputType.number:TextInputType.text,inputFormatters:numeric?[TextInputFormatter.withFunction((old,next){final value=grouped(next.text);return TextEditingValue(text:value,selection:TextSelection.collapsed(offset:value.length));})]:null,decoration:InputDecoration(isDense:true,contentPadding:const EdgeInsets.symmetric(horizontal:12,vertical:10),labelText:label,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14)))));
 Future<void> newGoal(BuildContext c)async{
 final name=TextEditingController(),target=TextEditingController();String chosen='💻';
 await showGeneralDialog(context:c,barrierDismissible:true,barrierLabel:tr('Yopish','Close','Закрыть'),barrierColor:Colors.black54,transitionDuration:Duration(milliseconds:300),transitionBuilder:(context,a,b,child)=>FadeTransition(opacity:a,child:ScaleTransition(scale:Tween<double>(begin:.94,end:1).animate(CurvedAnimation(parent:a,curve:Curves.easeOutCubic)),child:child)),pageBuilder:(d,a,b)=>StatefulBuilder(builder:(d,local)=>Dialog(insetPadding:const EdgeInsets.symmetric(horizontal:24,vertical:20),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(26)),child:ConstrainedBox(constraints:BoxConstraints(maxWidth:320),child:SingleChildScrollView(padding:const EdgeInsets.all(16),child:Column(mainAxisSize:MainAxisSize.min,children:[
 Row(children:[Expanded(child:Text(tr('Yangi maqsad','New goal','Новая цель'),style:TextStyle(fontSize:20,fontWeight:FontWeight.w600))),IconButton(onPressed:()=>Navigator.pop(d),icon:Icon(Icons.close,size:20))]),
 Wrap(spacing:5,children:['💻','📱','🚗','🏠','✈️','🎯'].map((e)=>InkWell(onTap:()=>local(()=>chosen=e),borderRadius:BorderRadius.circular(10),child:AnimatedContainer(duration:Duration(milliseconds:180),width:36,height:38,alignment:Alignment.center,decoration:BoxDecoration(color:chosen==e?green.withAlpha(55):Colors.grey.withAlpha(24),borderRadius:BorderRadius.circular(10),border:Border.all(color:chosen==e?green:Colors.transparent)),child:Text(e,style:TextStyle(fontSize:21))))).toList()),
 const SizedBox(height:16),TextField(controller:name,decoration:InputDecoration(hintText:tr('Maqsad nomi','Goal name','Название цели'),filled:true,fillColor:Theme.of(d).colorScheme.onSurface.withAlpha(12),border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),const SizedBox(height:16),
 Text(tr('Kerakli summa','Target amount','Целевая сумма'),style:const TextStyle(color:Colors.grey)),Row(mainAxisAlignment:MainAxisAlignment.center,children:[Flexible(child:IntrinsicWidth(child:TextField(controller:target,keyboardType:TextInputType.number,textAlign:TextAlign.center,style:const TextStyle(fontSize:30,fontWeight:FontWeight.w600),onChanged:(v){final f=grouped(v);if(f!=v)target.value=TextEditingValue(text:f,selection:TextSelection.collapsed(offset:f.length));},decoration:const InputDecoration(hintText:'0',border:InputBorder.none)))),const SizedBox(width:6),Text(currencyUnit)]),const SizedBox(height:12),
 FilledButton(style:FilledButton.styleFrom(backgroundColor:green,minimumSize:const Size(150,44)),onPressed:(){final t=parseAmount(target.text);if(locked||t==null||t<=0||name.text.trim().isEmpty)return;change(()=>goals.add({'id':recordId(),'name':name.text.trim(),'target':t,'saved':0,'emoji':chosen}));Navigator.pop(d);},child:Text(tr('Saqlash','Save','Сохранить')))

 ]))))));
 name.dispose();target.dispose();
 }
 Future<void> goalAmount(BuildContext c,Map<String,dynamic> g,int sign)async{final a=TextEditingController();await showDialog(context:c,builder:(d)=>AlertDialog(title:Text(sign==1?tr('Pul qo‘shish','Add money','Добавить деньги'):tr('Pul ayirish','Subtract money','Вычесть деньги')),content:field(a,tr('Summa','Amount','Сумма'),numeric:true),actions:[TextButton(onPressed:()=>Navigator.pop(d),child:Text(tr('Bekor qilish','Cancel','Отмена'))),FilledButton(onPressed:(){final n=parseAmount(a.text);if(n==null||n<=0||g['saved']+sign*n<0)return;change(()=>g['saved']+=sign*n);Navigator.pop(d);},child:Text(tr('Saqlash','Save','Сохранить')))]));a.dispose();}
}

class _MoliyaWave extends StatefulWidget {
 const _MoliyaWave();
 @override State<_MoliyaWave> createState()=>_MoliyaWaveState();
}
class _MoliyaWaveState extends State<_MoliyaWave> with SingleTickerProviderStateMixin {
 late final AnimationController controller;
 @override void initState(){super.initState();controller=AnimationController(vsync:this,duration:const Duration(milliseconds:4800));}
 @override void didChangeDependencies(){super.didChangeDependencies();if(MediaQuery.of(context).disableAnimations||!TickerMode.of(context)){controller.stop();}else if(!controller.isAnimating){controller.repeat();}}
 @override void dispose(){controller.dispose();super.dispose();}
 @override Widget build(BuildContext context){final reduced=MediaQuery.of(context).disableAnimations;return SizedBox(height:150,child:AnimatedBuilder(animation:controller,builder:(_,__)=>Row(crossAxisAlignment:CrossAxisAlignment.end,children:List.generate(5,(i){final phase=(controller.value+i*0.16)%1.0;final wave=Curves.easeInOut.transform(phase<0.5?phase*2:2-phase*2);return Expanded(child:Padding(padding:const EdgeInsets.symmetric(horizontal:5),child:Container(height:reduced?[85.0,125.0,48.0,90.0,45.0][i]:45+80*wave,decoration:BoxDecoration(color:Colors.grey.withAlpha(24),borderRadius:BorderRadius.circular(17)))));}))));}
}

class _StatsPainter extends CustomPainter{
 final List<num> values;final List<Color> colors;final int mode;
 _StatsPainter(this.values,this.colors,this.mode);
 @override void paint(Canvas canvas,Size size){
 final p=Paint()..color=colors.first;final total=values.fold<num>(0,(a,b)=>a+b);
 if(mode==0){p..style=PaintingStyle.stroke..strokeWidth=20..strokeCap=StrokeCap.round;final rect=(Offset.zero&size).deflate(13);if(total==0){canvas.drawOval(rect,p..color=const Color(0xff9ca3a8));return;}double start=-math.pi/2;for(int i=0;i<values.length;i++){final sweep=2*math.pi*values[i]/total;final gap=values.length==1?0.0:math.min(.27,sweep*.35);canvas.drawArc(rect,start+gap/2,sweep-gap,false,p..color=colors[i%colors.length]);start+=sweep;}return;}
 if(values.isEmpty)return;final max=values.fold<num>(1,(a,b)=>a>b?a:b);final h=size.height-4;
 if(mode==1){final path=Path()..moveTo(0,h);for(int i=0;i<values.length;i++){path.lineTo(values.length==1?size.width:i*size.width/(values.length-1),h-h*values[i]/max);}canvas.drawPath(path,p..style=PaintingStyle.stroke..strokeWidth=3..strokeJoin=StrokeJoin.round);return;}
 final step=size.width/values.length;for(int i=0;i<values.length;i++){final height=values[i]==0?2.0:h*values[i]/max;canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(i*step+(step-math.min(14.0,step*.76))/2,h-height,math.min(14.0,step*.76),height),Radius.circular(math.min(6,step*.3))),p..color=values[i]==0?Colors.grey.withAlpha(45):colors.first);}
 final avgY=h-h*total/values.length/max;for(double x=0;x<size.width;x+=8){canvas.drawLine(Offset(x,avgY),Offset(math.min(x+4,size.width),avgY),p..color=Colors.grey..strokeWidth=1);}
 }
 @override bool shouldRepaint(covariant _StatsPainter old)=>mode!=old.mode||!listEquals(values,old.values)||!listEquals(colors,old.colors);
}

class _DetailChart extends StatefulWidget{
 final String title,legend,previousLegend,averageLabel,trendHint;final List<num> values,previous;final List<String> labels,dates;final int mode;final Color foreground;
 const _DetailChart({required this.title,required this.values,required this.previous,required this.mode,required this.labels,required this.dates,required this.foreground,required this.legend,required this.previousLegend,required this.averageLabel,required this.trendHint});
 @override State<_DetailChart> createState()=>_DetailChartState();
}
class _DetailChartState extends State<_DetailChart>{
 int? selected;
 String compact(num n)=>n>=1000?'${(n/1000).toStringAsFixed(n%1000==0?0:1)}k':n.toStringAsFixed(0);
 @override Widget build(BuildContext context){
 final w=widget,v=w.values;final i=(selected??(w.mode==3?v.length-1:math.max(0,v.lastIndexWhere((n)=>n>0)))).clamp(0,v.length-1).toInt();
 final active=v.where((n)=>n>0).toList();final avg=active.isEmpty?0:v.fold<num>(0,(a,b)=>a+b)/(w.mode==3?active.length:v.length);
 return Container(margin:const EdgeInsets.only(bottom:10),padding:const EdgeInsets.all(16),decoration:BoxDecoration(color:Theme.of(context).cardColor,borderRadius:BorderRadius.circular(20),border:Border.all(color:Colors.grey.withAlpha(48))),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
 Row(children:[Expanded(child:Text(w.title,style:const TextStyle(fontSize:15,fontWeight:FontWeight.w700))),if(w.mode!=1)Flexible(child:Text(w.mode==3?'${w.averageLabel} ${compact(avg)}':'${w.dates[i]} · ${compact(v[i])}',textAlign:TextAlign.end,style:TextStyle(fontSize:10,color:w.mode==3?Colors.grey:w.foreground,fontWeight:FontWeight.w600)))]),
 const SizedBox(height:14),LayoutBuilder(builder:(context,box)=>GestureDetector(onTapDown:(e)=>setState(()=>selected=(e.localPosition.dx/box.maxWidth*v.length).floor().clamp(0,v.length-1).toInt()),onHorizontalDragUpdate:(e)=>setState(()=>selected=(e.localPosition.dx/box.maxWidth*v.length).floor().clamp(0,v.length-1).toInt()),child:SizedBox(height:145,width:double.infinity,child:CustomPaint(painter:_DetailPainter(v,w.previous,w.mode,i,w.foreground))))),
 Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[for(final j in (w.mode==3?List.generate(v.length,(i)=>i):[0,7,14,21,v.length-1])) if(j<v.length) Text(w.labels[j],style:TextStyle(fontSize:10,color:j==i?w.foreground:Colors.grey))]),
 if(w.mode==1)...[const SizedBox(height:14),Text('●  ${w.legend}  ${compact(v.last)}',style:TextStyle(color:w.foreground,fontSize:12)),if(w.previous.any((n)=>n>0))Text('●  ${w.previousLegend}  ${compact(w.previous.last)}',style:const TextStyle(color:Colors.grey,fontSize:12))],
 if(w.mode==3&&active.length<2)...[const SizedBox(height:10),Text(w.trendHint,style:TextStyle(fontSize:11,color:Colors.grey))]
 ]));
 }
}
class _DetailPainter extends CustomPainter{
 final List<num> v,prev;final int mode,selected;final Color fg;
 _DetailPainter(this.v,this.prev,this.mode,this.selected,this.fg);
 @override void paint(Canvas canvas,Size size){
 final max=[...v,...(mode==1?prev:<num>[])].fold<num>(1,(a,b)=>math.max(a,b));final h=size.height-8;final p=Paint();
 if(mode==1){void line(List<num> data,Color color){if(data.isEmpty)return;final path=Path()..moveTo(0,h);for(int i=0;i<data.length;i++){path.lineTo((i+1)*size.width/data.length,h-h*data[i]/max);}canvas.drawPath(path,p..color=color..style=PaintingStyle.stroke..strokeWidth=2..strokeJoin=StrokeJoin.round..strokeCap=StrokeCap.round);}if(prev.any((n)=>n>0))line(prev,Colors.grey.withAlpha(100));line(v,fg);return;}
 final step=size.width/v.length;final active=v.where((n)=>n>0).length;final avg=v.fold<num>(0,(a,b)=>a+b)/math.max(1,mode==3?active:v.length);final y=h-h*avg/max;
 for(double x=0;x<size.width;x+=8){canvas.drawLine(Offset(x,y),Offset(math.min(x+4,size.width),y),p..color=Colors.grey.withAlpha(110)..strokeWidth=1);}
 for(int i=0;i<v.length;i++){final width=mode==3?step*.8:math.min(6.0,step*.65);final bh=v[i]==0?(mode==3?5.0:0.0):h*v[i]/max;if(bh==0)continue;canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(i*step+(step-width)/2,h-bh,width,bh),Radius.circular(mode==3?10:3)),p..style=PaintingStyle.fill..color=i==selected&&v[i]>0?fg:Colors.grey.withAlpha(65));}
 }
 @override bool shouldRepaint(covariant _DetailPainter old)=>true;
}

class _IntroRing extends CustomPainter {
 final double progress; _IntroRing([this.progress=1]);
 @override void paint(Canvas c,Size s){final rect=Rect.fromCircle(center:s.center(Offset.zero),radius:s.width/2-9);double start=-math.pi/2;for(final item in [(0.5,const Color(0xfffa535e)),(.3,Colors.blue),(.2,Colors.orange)]){final sweep=item.$1*2*math.pi;final visible=(progress*2*math.pi-(start+math.pi/2)).clamp(0.0,sweep).toDouble();if(visible>.26)c.drawArc(rect,start+.13,visible-.26,false,Paint()..color=item.$2..style=PaintingStyle.stroke..strokeWidth=12..strokeCap=StrokeCap.round);start+=sweep;}}
 @override bool shouldRepaint(covariant _IntroRing oldDelegate)=>oldDelegate.progress!=progress;
}
class _IntroGoogle extends CustomPainter {
 @override void paint(Canvas c,Size s){final r=Rect.fromCircle(center:s.center(Offset.zero),radius:s.width*.37);final p=Paint()..style=PaintingStyle.stroke..strokeWidth=s.width*.17;for(final a in [(-.75,1.65,const Color(0xff4285f4)),(.9,1.45,const Color(0xff34a853)),(2.35,1.15,const Color(0xfffbbc05)),(3.5,2.0,const Color(0xffea4335))]){if(a.$1==-.75)continue;c.drawArc(r,a.$1,a.$2,false,p..color=a.$3);}c.drawArc(r,0,.9,false,p..color=const Color(0xff4285f4));c.drawLine(Offset(s.width*.5,s.height*.5),Offset(s.width*.9,s.height*.5),p);}
 @override bool shouldRepaint(covariant CustomPainter oldDelegate)=>false;
}

class _PinPad extends StatefulWidget{
 final String title;final String? subtitle;final int length;final bool enabled;final ValueChanged<String> onComplete;final VoidCallback? onBiometric;final int errorTick;
 const _PinPad({required this.title,this.subtitle,required this.length,required this.onComplete,this.enabled=true,this.onBiometric,this.errorTick=0});
 @override State<_PinPad> createState()=>_PinPadState();
}
class _PinPadState extends State<_PinPad> with SingleTickerProviderStateMixin{
 late final AnimationController shake=AnimationController(vsync:this,duration:const Duration(milliseconds:420));
 @override void didUpdateWidget(covariant _PinPad oldWidget){super.didUpdateWidget(oldWidget);if(oldWidget.errorTick!=widget.errorTick)shake.forward(from:0);}
 @override void dispose(){shake.dispose();super.dispose();}
 String value='';
 void add(String n){if(!widget.enabled||value.length>=widget.length)return;setState(()=>value+=n);if(value.length==widget.length){final result=value;setState(()=>value='');widget.onComplete(result);}}
 @override Widget build(BuildContext c){final colors=Theme.of(c).colorScheme;Widget key(String n)=>InkWell(borderRadius:BorderRadius.circular(40),onTap:widget.enabled?()=>add(n):null,child:Container(width:72,height:72,alignment:Alignment.center,decoration:BoxDecoration(shape:BoxShape.circle,color:colors.onSurface.withAlpha(13)),child:Text(n,style:const TextStyle(fontSize:29,fontWeight:FontWeight.w700))));return Column(mainAxisSize:MainAxisSize.min,children:[const Icon(Icons.lock_outline,size:38),const SizedBox(height:22),Text(widget.title,textAlign:TextAlign.center,style:const TextStyle(fontSize:23,fontWeight:FontWeight.w700)),if(widget.subtitle!=null)...[const SizedBox(height:18),Text(widget.subtitle!,textAlign:TextAlign.center,style:TextStyle(fontSize:14,color:colors.onSurface.withAlpha(155)))],const SizedBox(height:32),AnimatedBuilder(animation:shake,builder:(context,child)=>Transform.translate(offset:Offset(math.sin(shake.value*math.pi*8)*9*(1-shake.value),0),child:child),child:Wrap(spacing:24,runSpacing:8,children:List.generate(widget.length,(i)=>AnimatedContainer(duration:const Duration(milliseconds:140),width:12,height:12,decoration:BoxDecoration(shape:BoxShape.circle,color:i<value.length?colors.onSurface:Colors.transparent,border:Border.all(color:colors.onSurface.withAlpha(150))))))),const SizedBox(height:42),for(int row=0;row<3;row++)Padding(padding:const EdgeInsets.only(bottom:14),child:Row(mainAxisAlignment:MainAxisAlignment.spaceEvenly,children:List.generate(3,(i)=>key((row*3+i+1).toString())))),Row(mainAxisAlignment:MainAxisAlignment.spaceEvenly,children:[SizedBox(width:72,child:IconButton(onPressed:widget.enabled?widget.onBiometric:null,icon:Icon(Icons.fingerprint,size:34,color:widget.onBiometric==null?Colors.transparent:const Color(0xfffa535e)))),key('0'),SizedBox(width:72,child:IconButton(onPressed:widget.enabled?(){if(value.isNotEmpty)setState(()=>value=value.substring(0,value.length-1));}:null,icon:const SizedBox(width:38,height:23,child:CustomPaint(painter:_PinDeletePainter()))))])]);}
}

class _PinDeletePainter extends CustomPainter{const _PinDeletePainter();@override void paint(Canvas c,Size s){final p=Path()..moveTo(0,s.height/2)..lineTo(11,2)..quadraticBezierTo(13,0,16,0)..lineTo(s.width-5,0)..quadraticBezierTo(s.width,0,s.width,5)..lineTo(s.width,s.height-5)..quadraticBezierTo(s.width,s.height,s.width-5,s.height)..lineTo(16,s.height)..quadraticBezierTo(13,s.height,11,s.height-2)..close();c.drawPath(p,Paint()..color=Colors.white);final ink=Paint()..color=Colors.black..strokeWidth=1.7..strokeCap=StrokeCap.round;c.drawLine(Offset(18,6),Offset(29,s.height-6),ink);c.drawLine(Offset(29,6),Offset(18,s.height-6),ink);}@override bool shouldRepaint(covariant CustomPainter oldDelegate)=>false;}

// Release build trigger: versioned APK packaging.

class _IntroSlide extends StatelessWidget {
 const _IntroSlide({super.key,required this.animation,required this.index,required this.currentIndex,required this.direction,required this.child});
 final Animation<double> animation;
 final int index;
 final int Function() currentIndex;
 final int Function() direction;
 final Widget child;
 @override Widget build(BuildContext context)=>AnimatedBuilder(animation:animation,child:child,builder:(context,content){final current=currentIndex();final direction=index==current?this.direction().toDouble():index<current?-1.0:1.0;return Opacity(opacity:animation.value.clamp(0.0,1.0).toDouble(),child:FractionalTranslation(translation:Offset(direction*(1-animation.value)*.12,0),child:content));});
}

TextTheme emojiTextTheme(TextTheme t)=>t.copyWith(displayLarge:t.displayLarge?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),displayMedium:t.displayMedium?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),displaySmall:t.displaySmall?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),headlineLarge:t.headlineLarge?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),headlineMedium:t.headlineMedium?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),headlineSmall:t.headlineSmall?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),titleLarge:t.titleLarge?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),titleMedium:t.titleMedium?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),titleSmall:t.titleSmall?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),bodyLarge:t.bodyLarge?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),bodyMedium:t.bodyMedium?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),bodySmall:t.bodySmall?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),labelLarge:t.labelLarge?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),labelMedium:t.labelMedium?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']),labelSmall:t.labelSmall?.copyWith(fontFamilyFallback:const ['MoliyaEmoji']));
