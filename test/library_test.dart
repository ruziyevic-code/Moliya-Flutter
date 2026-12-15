import 'package:flutter_test/flutter_test.dart';
import 'package:focustube/main.dart';
void main(){
 test('old library records migrate without losing progress',(){
 final m=Media.from({'id':'a','name':'Podcast','path':'/tmp/a.mp3','cat':'Podcast','video':false,'size':100,'pos':35,'duration':100});
 expect(m.pos,35);expect(m.finished,false);expect(m.note,'');
 m.note='Important';m.finished=true;m.lastOpened=42;
 final result=Media.from(m.toJson());
 expect(result.note,'Important');expect(result.finished,true);expect(result.lastOpened,42);
 });
 test('duration format',(){expect(clock(125),'2:05');});
}
