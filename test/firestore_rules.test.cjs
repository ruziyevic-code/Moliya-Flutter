const {initializeTestEnvironment,assertFails,assertSucceeds}=require('@firebase/rules-unit-testing');
const {doc,setDoc,getDoc,deleteDoc,serverTimestamp}=require('firebase/firestore');
const {test,before,after}=require('node:test');
const fs=require('node:fs');
let env;
before(async()=>{env=await initializeTestEnvironment({projectId:'demo-moliya',firestore:{rules:fs.readFileSync('firestore.rules','utf8')}});});
after(async()=>{if(env)await env.cleanup();});
const payload=(revision=1)=>({schemaVersion:2,revision,payload:'{"tx":[],"goals":[]}',updatedAt:serverTimestamp()});
test('only authenticated Google account owner may read/write own cloud ledger',async()=>{
 const a=env.authenticatedContext('accountA',{firebase:{sign_in_provider:'google.com'}}).firestore();
 const b=env.authenticatedContext('accountB',{firebase:{sign_in_provider:'google.com'}}).firestore();
 const guest=env.unauthenticatedContext().firestore();
 const password=env.authenticatedContext('accountA',{firebase:{sign_in_provider:'password'}}).firestore();
 const path='users/accountA';
 await assertSucceeds(setDoc(doc(a,path),payload()));
 await assertSucceeds(getDoc(doc(a,path)));
 await assertFails(getDoc(doc(b,path)));
 await assertFails(setDoc(doc(b,path),payload(2)));
 await assertFails(deleteDoc(doc(b,path)));
 await assertFails(getDoc(doc(guest,path)));
 await assertFails(setDoc(doc(guest,'users/guest'),payload()));
 await assertFails(getDoc(doc(password,path)));
 await assertFails(setDoc(doc(a,path),payload(1)));
 await assertSucceeds(setDoc(doc(a,path),payload(2)));
 await assertFails(setDoc(doc(a,path),{...payload(3),extra:'unexpected'}));
 await assertFails(setDoc(doc(a,path),{...payload(3),payload:'x'.repeat(750001)}));
 await assertSucceeds(deleteDoc(doc(a,path)));
});
test('legacy schema can be upgraded by its owner',async()=>{
 const a=env.authenticatedContext('legacy',{firebase:{sign_in_provider:'google.com'}}).firestore();
 const path='users/legacy';
 await assertSucceeds(setDoc(doc(a,path),{schemaVersion:1}));
 await assertSucceeds(setDoc(doc(a,path),payload()));
 await assertFails(setDoc(doc(a,path),{schemaVersion:1}));
});

test('same Google UID restores goals and ledger from a fresh Firestore client',async()=>{
 const uid='reinstall-account';
 const auth={firebase:{sign_in_provider:'google.com'}};
 const before=env.authenticatedContext(uid,auth).firestore();
 const path='users/'+uid;
 const snapshot={tx:[{id:'income',type:'in',amount:120000,cat:'Ish',date:'2026-12-18',note:''}],goals:[{id:'phone',name:'Telefon olish',target:2000000,saved:350000,emoji:'📱'}]};
 await assertSucceeds(setDoc(doc(before,path),{...payload(),payload:JSON.stringify(snapshot)}));
 // A separate client has no data cached by the original installation.
 const after=env.authenticatedContext(uid,auth).firestore();
 const result=await assertSucceeds(getDoc(doc(after,path)));
 require('node:assert/strict').deepEqual(JSON.parse(result.data().payload),snapshot);
 const another=env.authenticatedContext('different-reinstall-account',auth).firestore();
 await assertFails(getDoc(doc(another,path)));
 await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(),path)));
});
