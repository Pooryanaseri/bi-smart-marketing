import {test} from 'node:test';
import assert from 'node:assert/strict';
import {portfolioSignal,comparePortfolio} from '../src/lib/support-priority.mjs';
const store=(patch={})=>({goalVisible:true,target:1000,actual:400,pace:50,remainingDays:30,subscriptionDays:30,openCases:0,due:0,pending:0,agents:[{idle:false}],tasksVisible:true,...patch});
test('revenue gap uses time elapsed, with strict ten-point threshold; never invents uplift',()=>{
  assert.equal(portfolioSignal(store()).behind,false);
  const s=portfolioSignal(store({actual:390}));
  assert.equal(s.behind,true); assert.equal(s.priority,2);assert.equal(s.remaining,610);assert.equal(s.progress,39);
  assert.equal(portfolioSignal(store({actual:250})).priority,3);
  assert.equal(portfolioSignal(store({actual:390,remainingDays:7})).priority,3);
  assert.equal(portfolioSignal(store({actual:1400})).remaining,0);
});
test('hidden and undefined goals are distinct; neither becomes zero achievement',()=>{
  const hidden=portfolioSignal(store({goalVisible:false,actual:0}));assert.equal(hidden.progress,null);assert.equal(hidden.behind,false);assert.equal(hidden.reasons.length,0);
  const missing=portfolioSignal(store({target:null,actual:null}));assert.equal(missing.progress,null);assert.equal(missing.priority,1);
  assert.equal(portfolioSignal(store({actual:null})).progress,null);
});
test('urgent followups, cases, unassigned stores and renewals rank before ordinary pending decisions',()=>{
  for(const input of [{due:1},{openCases:1},{subscriptionDays:3},{subscriptionDays:-1},{agents:[]}]) assert.equal(portfolioSignal(store(input)).priority,3);
  assert.equal(portfolioSignal(store({subscriptionDays:10})).priority,2);
  assert.equal(portfolioSignal(store({pending:2})).priority,1);
  assert.equal(portfolioSignal(store(),1).priority,3);
  assert.equal(portfolioSignal(store({agents:[{idle:true}],tasksVisible:false})).priority,0);
});
test('stable ranking favors urgent stores and then greater documented gap',()=>{
 const rows=[{id:'a',name:'الف',signal:portfolioSignal(store())},{id:'b',name:'ب',signal:portfolioSignal(store({due:1}))},{id:'c',name:'ج',signal:portfolioSignal(store({actual:0}))}];
 assert.deepEqual(rows.sort(comparePortfolio).map(x=>x.id),['c','b','a']);
});
