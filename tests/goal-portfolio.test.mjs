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
