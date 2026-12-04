import test from 'node:test';
import assert from 'node:assert/strict';
import {restockPlan} from '../src/lib/goal-restock.mjs';

const restockAlternatives = (...args) => restockPlan(...args).alternatives;

const line = {on_hand:0,weekly_demand:7,evidence:{lead_days:7,cover_days:14},demand_source:'velocity'};
const options = [
  {...line,product_id:'a',product_name:'الف',unit_cost:50,sale_price:100,need_qty:2},
  {...line,product_id:'b',product_name:'ب',unit_cost:20,sale_price:60,need_qty:3},
];

test('the same purchasing budget changes priority as the revenue gap closes', () => {
  const high = restockAlternatives(options,100,200,30);
  const low = restockAlternatives(options,100,150,30);
  assert.deepEqual(high.map(x=>[x.id,x.cost,x.revenue,x.gross]),[['a',100,200,100],['b',60,180,120]]);
  assert.deepEqual(low.map(x=>[x.id,x.coverage]),[['b',150],['a',150]]);
  assert.equal(restockAlternatives(options,100,0,30)[0].id,'b');
});
test('only affordable units sellable after delivery and before the period ends are counted', () => {
  const a = {...options[0],need_qty:12,on_hand:9};
  assert.equal(restockAlternatives([a],500,500,10)[0].units,1);
  assert.equal(restockAlternatives([a],99,500,30)[0].units,1);
  for (const [lines,cash,days] of [[[a],0,30],[[a],50,7],[[{...a,sale_price:null}],500,30],
    [[{...a,on_hand:100}],500,30],[[{...a,unit_cost:100}],500,30]]) {
    assert.deepEqual(restockAlternatives(lines,cash,500,days),[]);
  }
});

test('mixed orders share cash and count the gap once; small cases match an independent oracle', () => {
  const lines = [[6,13],[4,9],[3,6]].map(([unit_cost,sale_price],i)=>({...line,
    product_id:String(i),product_name:String(i),unit_cost,sale_price,need_qty:2}));
  for (const cash of [3,6,9,10,12,16,24]) for (const gap of [0,7,18,22,100]) {
    const {basket} = restockPlan(lines,cash,gap,30);
    const feasible=[];
    for (let a=0;a<=2;a++) for (let b=0;b<=2;b++) for (let c=0;c<=2;c++) {
      const cost=6*a+4*b+3*c,revenue=13*a+9*b+6*c;
      if (cost<=cash) feasible.push([Math.min(gap,revenue),revenue-cost,cost]);
    }
    feasible.sort((a,b)=>b[0]-a[0] || b[1]-a[1] || a[2]-b[2]);
    assert.deepEqual([basket.coverage,basket.gross,basket.cost],feasible[0]);
    assert.equal(basket.exact,true);
    assert.equal(basket.remaining,cash-basket.cost);
  }
  const {basket,alternatives} = restockPlan(lines,10,30,30);
  assert.equal(basket.items.length,2);
  assert.deepEqual([basket.cost,basket.revenue,basket.gross],[10,22,12]);
  assert.ok(basket.revenue>alternatives[0].revenue);
});
test('large assortments report approximate results and respect the shared cash and demand caps', () => {
  const lines=Array.from({length:80},(_,i)=>({...line,product_id:String(i),product_name:String(i),
    need_qty:3,unit_cost:1.55+i,sale_price:4+i}));
  const {basket} = restockPlan(lines,100,300,30);
  assert.equal(basket.exact,false);
  assert.ok(basket.cost<=100);
  assert.ok(basket.items.every(x=>Number.isInteger(x.units) && x.units>0 && x.units<=3));
  assert.equal(Math.round((basket.cost+basket.remaining)*100),10000);
  assert.equal(restockPlan(lines,0,300,30).basket,null);
});

test('weaker demand keeps the order fixed and counts current stock before newly ordered units', () => {
  const product = {...options[0], unit_cost:1.55, sale_price:4.15, need_qty:20,
    on_hand:12, weekly_demand:14, evidence:{lead_days:7,cover_days:7}};
  // Base: 14 units sell after delivery. Stress: 1.5 existing units remain at delivery,
  // and 10.5 units of demand in the next week leave room for 9 new units.
  const {basket} = restockPlan([product],30,22,14);
  assert.equal(basket.items[0].units,14);
  assert.deepEqual(basket.downside,{demandDropPercent:25,revenue:37.35,gross:23.4,coverage:22,unsoldCost:7.75});
  const allSold = restockPlan([product],3.1,100,14).basket;
  assert.equal(allSold.downside.unsoldCost,0);
  assert.equal(allSold.downside.revenue,allSold.revenue);
  const noneSold = restockPlan([{...product,on_hand:22}],30,100,14).basket;
  assert.equal(noneSold.downside.gross,0);
  assert.equal(noneSold.downside.unsoldCost,noneSold.cost);
});
