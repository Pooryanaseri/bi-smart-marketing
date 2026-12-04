import test from 'node:test';
import assert from 'node:assert/strict';
import {choosePortfolio} from '../src/lib/goal-portfolio.mjs';

const offers = [[100,30,4,'a','x'],[80,60,3,'b','x'],[60,30,5,'b','y'],[50,40,2,'a','z'],[500,-1,0,'c','z']]
  .map(([revenue,profit,cost,customer,product],i)=>({id:String(i),customer,product,revenue,profit,cost,stock:1}));
test('goal, consented customer overlap, available units, margin, time and budget constrain the review list',()=>{
  for (const gap of [0,75,150,500]) for (const budget of [0,4,8,20]) for (const capacity of [0,1,3]) {
    const limits = {gap,budget,capacity,minMargin:20};
    const result = choosePortfolio(offers,limits);
    const feasible = Array.from({length:2**offers.length},(_,mask)=>offers.filter((_,i)=>mask & (1<<i)))
      .filter(set=>set.length<=capacity && new Set(set.map(o=>o.customer)).size===set.length &&
        new Set(set.map(o=>o.product)).size===set.length && set.every(o=>o.profit>=o.revenue*.2))
      .map(set=>({revenue:set.reduce((a,o)=>a+o.revenue,0),profit:set.reduce((a,o)=>a+o.profit,0),cost:set.reduce((a,o)=>a+o.cost,0)}))
      .filter(o=>o.cost<=budget).sort((a,b)=>Math.min(gap,b.revenue)-Math.min(gap,a.revenue)||b.profit-a.profit||a.cost-b.cost);
    assert.deepEqual([Math.min(gap,result.revenue),result.profit,result.cost],[Math.min(gap,feasible[0].revenue),feasible[0].profit,feasible[0].cost]);
  }
});

test('actuals drive the next choice when a 500 million goal is reassessed', async () => {
  const { revenuePath, revenueScenarios } = await import('../src/lib/revenue-path.mjs');
  const goal = {target:500e6,actual:280e6,recent_week:140e6*7/9,preceding_week:70e6};
  assert.equal(revenuePath(goal,16,25).scheduled,320e6);
  const recent = revenueScenarios(goal,16,25).recent;
  assert.deepEqual(recent,{end:420e6,gap:80e6});
  const candidates = [
    {id:'repeat',customer:'a',product:null,stock:0,revenue:80e6,profit:12e6,cost:1e6},
    {id:'cross_sell',customer:'a',product:'b',stock:1,revenue:40e6,profit:18e6,cost:2e6},
  ];
  const limits = {gap:recent.gap,capacity:1,budget:2e6,minMargin:10};
  assert.deepEqual(choosePortfolio(candidates,limits).ids,['repeat']);
  // Only a new observed invoice changes actuals. Recompute the same day's
  // choice on the new snapshot, keeping both complete prior weeks fixed.
  const updated = {...goal,actual:goal.actual+50e6};
  const revised = revenueScenarios(updated,16,25).recent;
  assert.equal(revised.gap,30e6);
  assert.deepEqual(choosePortfolio(candidates,{...limits,gap:revised.gap}).ids,['cross_sell']);
});
