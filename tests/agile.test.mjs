import test from 'node:test';
import assert from 'node:assert/strict';
import {rank,connected,outcomes} from '../src/modules/support/economic.ts';
import {readFinding} from '../src/modules/support/finding.ts';
const day='2026-12-30';
test('financial and implementation signals break ties without displacing due reviews',()=>{
 const a={severity:3,urgency:3,confidence:3,impact:'both',expense:1,effort:1,delay:1};
 for(const key of ['expense','effort','delay']) assert.ok(rank(a,day)>rank({...a,[key]:3},day));
 assert.ok(rank(a,day)>rank({...a,confidence:1},day));
 assert.ok(rank(a,day)>rank({...a,impact:'other'},day));
 assert.ok(rank({...a,urgency:1,severity:1,due:day},day)>rank(a,day,true));
});
test('related causes link symmetrically, without identifying them as a single diagnosis',()=>{
 const a={id:'a',topic:'sales'},b={id:'b',topic:'convert'};
 assert.ok(connected(a,b)&&connected(b,a));
 assert.ok(!connected(a,a)&&!connected(a,{...b,topic:'other'}));
 assert.ok(connected({...a,related:['ads']},{...b,topic:'ads'}));
});
test('review choices preserve the existing text format and reject invalid cost levels',()=>{
 const f=new FormData();
 for(const [k,v] of Object.entries({title:'تبدیل فروش',topic:'sales',stage:'closed',impact:'both',severity:2,urgency:2,confidence:2,expense:1,delay:3,effort:2}))f.set(k,String(v));
 for(const result of [...outcomes,'نتیجه سفارشی']){f.set('result',result);assert.equal(readFinding(f).result,result)}
 f.set('expense','4');assert.throws(()=>readFinding(f));
});
