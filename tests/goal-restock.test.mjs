import test from 'node:test';
import assert from 'node:assert/strict';
import {restockAlternatives} from '../src/lib/goal-restock.mjs';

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
