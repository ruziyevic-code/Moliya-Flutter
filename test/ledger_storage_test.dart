import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:moliya/main.dart';

Map<String,dynamic> ledger(int amount,String goal)=>{'tx':[{'amount':amount,'type':'in','date':'2026-12-18','cat':'Ish'}],'goals':[{'name':goal,'saved':0,'target':100000}],'currency':'UZS','order':[0,1,2,3,4],'hidden':[]};
void main(){
 TestWidgetsFlutterBinding.ensureInitialized();
 setUp(()=>SharedPreferences.setMockInitialValues({}));
 test('guest, account A and account B remain isolated after restart',() async{
  final prefs=await SharedPreferences.getInstance();
  final store=LedgerStorage(prefs);
  await store.write('A',ledger(25000,'Telefon'));
  expect(store.read(null),isNull);
  expect(store.read('B'),isNull);
  await store.write(null,ledger(10,'Guest'));
  await store.write('B',ledger(60000,'B goal'));
  final restarted=LedgerStorage(await SharedPreferences.getInstance());
  expect(restarted.read('A')!['tx'][0]['amount'],25000);
  expect(restarted.read('A')!['goals'][0]['name'],'Telefon');
  expect(restarted.read(null)!['tx'][0]['amount'],10);
  expect(restarted.read('B')!['tx'][0]['amount'],60000);
 });
 test('queued writes capture their account and latest snapshot',() async{
  final store=LedgerStorage(await SharedPreferences.getInstance());
  final first=store.write('A',ledger(1,'first'));
  final second=store.write(null,ledger(2,'guest'));
  final third=store.write('A',ledger(3,'last'));
  await Future.wait([first,second,third]);
  expect(store.read('A')!['tx'][0]['amount'],3);
  expect(store.read(null)!['tx'][0]['amount'],2);
 });
 test('legacy data is not visible before explicit migration',() async{
  SharedPreferences.setMockInitialValues({'data':jsonEncode(ledger(42,'Legacy')),'monthly_limit_UZS':800,'custom_categories':['Books']});
  final prefs=await SharedPreferences.getInstance(),store=LedgerStorage(await SharedPreferences.getInstance());
  expect(store.hasLegacy,isTrue);
  expect(store.read(null),isNull);
  expect(store.read('A'),isNull);
  await store.migrateLegacy('A',['UZS']);
  expect(store.read('A')!['tx'][0]['amount'],42);
  expect(store.read('A')!['goals'][0]['name'],'Legacy');
  expect(prefs.getInt(store.key('A','monthly_limit_UZS')),800);
  expect(prefs.getStringList(store.key('A','custom_categories')),['Books']);
  expect(store.read(null),isNull);
  expect(store.read('B'),isNull);
  expect(store.hasLegacy,isFalse);
 });
 test('migration never overwrites a nonempty account',() async{
  SharedPreferences.setMockInitialValues({'data':jsonEncode(ledger(42,'Legacy'))});
  final store=LedgerStorage(await SharedPreferences.getInstance());
  await store.write('A',ledger(9,'Saved'));
  await expectLater(store.migrateLegacy('A',['UZS']),throwsStateError);
  expect(store.read('A')!['tx'][0]['amount'],9);
  expect(store.hasLegacy,isTrue);
 });
 test('deleting one account does not touch guest or other UID',() async{
  final prefs=await SharedPreferences.getInstance(),store=LedgerStorage(await SharedPreferences.getInstance());
  await store.write('a',ledger(1,'A'));
  await store.write('a.b',ledger(2,'B'));
  await store.write(null,ledger(3,'Guest'));
  await prefs.setInt(store.key('a','monthly_limit_UZS'),100);
  await store.deleteScope('a');
  expect(store.read('a'),isNull);
  expect(prefs.getInt(store.key('a','monthly_limit_UZS')),isNull);
  expect(store.read('a.b')!['tx'][0]['amount'],2);
  expect(store.read(null)!['tx'][0]['amount'],3);
 });
}
