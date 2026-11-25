import { test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

test('revenue target can precede a profit target and belongs to one store', async () => {
  const db = client();
  const a = seedUuid('seller:negarin');
  const b = seedUuid('seller:arian');
  const save = `INSERT INTO public.revenue_goals(horizon_months,month_start,month_end,target)
    VALUES(3,current_date,current_date+89,$1) ON CONFLICT(seller_id,horizon_months,month_start)
    DO UPDATE SET target=excluded.target`;
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      await db.query(save, [10000000]);
      await db.query('SELECT public.set_profit_goal(3,current_date,current_date+89,current_date,2000000)');
      await db.query(save, [12000000]);
      const rows = await db.query(`SELECT r.target::int, p.target_profit::int FROM public.revenue_goals r
        JOIN public.profit_goals p USING(seller_id,horizon_months,month_start) WHERE month_start=current_date`);
      assert.deepEqual(rows.rows, [{target:12000000,target_profit:2000000}]);
      await db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(b))]);
      assert.equal((await db.query('SELECT target FROM public.revenue_goals')).rowCount, 0);
    });
    await asClaims(db, tenant(a), () => expectSqlError(db, save, [7], '42501'));
  } finally {
    await db.end();
  }
});
