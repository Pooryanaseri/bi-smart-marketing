import type { PoolClient } from 'pg';
import { getBuyPlan } from '@/modules/forecast';
import { restockPlan } from '@/lib/goal-restock.mjs';

export async function getGoalRestock(db: PoolClient, asOf:string, purchase:number, gap:number, daysLeft:number) {
  if (purchase <= 0 || daysLeft <= 0) return {alternatives:[],basket:null};
  const lines = (await getBuyPlan(db,asOf,purchase)).filter(line=>line.need_qty>0);
  const prices = await db.query<{id:string;price:number}>(
    'SELECT id,sale_price::float8 AS price FROM public.products WHERE id=ANY($1::uuid[])',
    [lines.map(line=>line.product_id)]);
  const byId = new Map(prices.rows.map(p=>[p.id,p.price]));
  return restockPlan(lines.map(line=>({...line,sale_price:byId.get(line.product_id) ?? null})),purchase,gap,daysLeft);
}
