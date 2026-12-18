import 'package:flutter_test/flutter_test.dart';
import 'package:moliya/main.dart';

Map<String,dynamic> ledger(List<Map<String,dynamic>> records)=>{...LedgerMerge.empty(),'tx':records};
Map<String,dynamic> tx(String id,int amount)=>{'id':id,'type':'in','amount':amount,'cat':'Ish','date':'2026-12-18','note':''};
void main(){
 test('new device restores account records instead of overwriting them',(){
  final remote=ledger([tx('one',5)]);
  expect(LedgerMerge.merge(null,LedgerMerge.empty(),remote),remote);
 });
 test('new account uploads the local data',(){
  final local=ledger([tx('one',5)]);
  expect(LedgerMerge.merge(null,local,null),local);
 });
 test('independent offline additions from two devices both survive',(){
  final base=ledger([tx('one',5)]);
  final local=ledger([tx('one',5),tx('two',15)]);
  final remote=ledger([tx('one',5),tx('three',25)]);
  final merged=LedgerMerge.merge(base,local,remote);
  expect((merged['tx'] as List).map((e)=>e['id']).toSet(),{'one','two','three'});
 });
 test('deletions propagate without resurrecting old records',(){
  final base=ledger([tx('one',5),tx('two',10)]);
  final local=ledger([tx('two',10)]);
  final remote=ledger([tx('one',5),tx('two',10),tx('three',25)]);
  final merged=LedgerMerge.merge(base,local,remote);
  expect((merged['tx'] as List).map((e)=>e['id']).toSet(),{'two','three'});
 });
 test('simultaneous edits require conflict resolution, retain independent changes',(){
  final base=ledger([tx('one',5)]);
  final local=ledger([tx('one',15),tx('two',30)]);
  final remote=ledger([tx('one',25),tx('three',50)]);
  expect(()=>LedgerMerge.merge(base,local,remote),throwsA(isA<CloudConflict>()));
  final merged=LedgerMerge.merge(base,local,remote,preferLocal:false);
  expect((merged['tx'] as List).firstWhere((e)=>e['id']=='one')['amount'],25);
  expect((merged['tx'] as List).map((e)=>e['id']).toSet(),{'one','two','three'});
 });
 test('first sync on two populated devices is not destructive',(){
  expect(()=>LedgerMerge.merge(null,ledger([tx('one',5)]),ledger([tx('two',8)])),throwsA(isA<CloudConflict>()));
 });
 test('different currency conflict never mixes amounts',(){
  final base=LedgerMerge.empty();
  final local=ledger([tx('one',5)]);
  final remote={...LedgerMerge.empty(),'currency':'USD'};
  expect(()=>LedgerMerge.merge(base,local,remote),throwsA(isA<CloudConflict>()));
 });
 test('invalid snapshot rejected',(){
  expect(()=>LedgerMerge.validate({'tx':[]}),throwsFormatException);
  expect(()=>LedgerMerge.validate(ledger([tx('same',5),tx('same',10)])),throwsFormatException);
 });
}
