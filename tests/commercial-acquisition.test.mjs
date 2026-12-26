import test from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import {
  context,
  share,
  reply,
  insight,
  opportunities,
  offer,
  play,
  winner,
  tailor,
} from '../src/modules/hub/commerce.ts';
import { items, recommend, exhausted, value90 } from '../src/modules/hub/routes.ts';
import { kit } from '../src/modules/hub/hosts.ts';
const p = { id: 'a', category: 'طلا', name: 'مدل اول', price: 1000, stock: 2, margin: 300 },
  q = { ...p, id: 'b', price: 800, name: 'مدل دوم' };
const t = {
  posted_at: '2026-01-01',
  stock: true,
  active: true,
  route: 'local',
  focus_product: p.id,
  days: 115,
  window_days: 14,
  views: 45,
  forms: 18,
  submitted: 16,
  requests: 12,
  buyers: 6,
  newcomers: 5,
  spend: 200,
  gain: 450,
  mature90: 6,
  repeats: 2,
  repeatProfit: 300,
};
test('Offer uses the lower verified margin and comparable stock', () => {
  assert.match(offer({ ...p, companion: 'b', joint: 4 }, [p, q], 200, 'explore').text, /مشترک/);
  assert.equal(play('پوشاک').route, 'social');
  assert.equal(offer(p, [p, q], 200, 'compare').gift, 20);
  assert.match(offer(p, [p, q], 200, 'compare').text, /مدل دوم/);
  assert.equal(offer(p, [p, q], 0, 'trust').gift, 0);
  assert.equal(offer({ ...p, stock: 1 }, [p], 800, 'trust').gift, 0);
  assert.doesNotMatch(offer(p, [p, { ...q, category: 'x' }], 100, 'compare').text, /مدل دوم/);
});
test('Trade, reason and request trend guide a limited test', () => {
  const needs = [{ product: q.name, total: 5, prior: 2, reason: 'payment' }];
  assert.equal(insight([]), '');
  assert.match(insight(needs), /پرداخت/);
  const k = tailor(kit([p, q], needs, 'explore', []), play('jewelry'), [p, q], needs, []);
  assert.equal(k.p.id, 'b');
  assert.equal(k.days, 30);
  assert.match(k.brief.caption, /پرداخت/);
  assert.equal(play('cafe').days, 7);
  assert.equal(play('salon').route, 'social');
});
test('Responses honor due dates and the actual obstacle', () => {
  const x = {
    product: p.name,
    stage: 'needs',
    barrier: 'budget',
    alternative: q.name,
    next_day: '2026-01-02',
  };
  assert.equal(reply(x, '2026-01-01'), null);
  assert.equal(reply({ ...x, stage: 'lost' }, '2026-01-02'), null);
  assert.match(reply(x, '2026-01-02'), /مدل دوم/);
  assert.match(reply({ ...x, stock: false }, '2026-01-02'), /موجود/);
  assert.match(reply({ ...x, barrier: 'payment' }, '2026-01-02'), /بررسی/);
});
test('Mature value changes channel ranking only with evidence; two failures block automatic retries', () => {
  assert.equal(value90(t), 550);
  assert.equal(value90({ ...t, mature90: 5 }), null);
  assert.equal(value90({ ...t, repeatProfit: null }), null);
  assert.equal(recommend([t, { ...t, route: 'partner', repeatProfit: 800 }], false).route, 'partner');
  const bad = { ...t, gain: 0, newcomers: 0 };
  assert.ok(exhausted(bad, [bad, bad]));
  assert.equal(exhausted(bad, [bad, t, bad]), false);
  assert.notEqual(recommend([bad, bad], false, 'local').route, 'local');
  assert.equal(kit([p], [], 'trust', [bad, bad]), null);
  assert.deepEqual(winner([t]), { route: 'local', approach: 'guide' });
  assert.equal(winner([bad]), undefined);
});
test('Owner participation is voluntary, excludes self, requires five matching votes and can be withdrawn', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const ctx = await context(db);
      assert.equal(ctx.peer, null);
      await opportunities(db);
      assert.ok((await items(db))[0].margin > 0);
      const trade = ctx.trade === 'other' ? 'jewelry' : ctx.trade;
      const read = async () => (await db.query('select public.acquisition_peers() as p')).rows[0].p;
      const demo = (await db.query('select is_demo from public.sellers where id=app.current_seller_id()'))
        .rows[0].is_demo;
      const add = async (n, mode = demo) =>
        asRole(db, 'none', async () => {
          await db.query("select set_config('request.jwt.claims','{}',true)");
          await db.query(
            `with sellers as (insert into public.sellers(id,name) select gen_random_uuid(),'Test' from generate_series(1,$1::int) returning id) insert into public.acquisition_votes(seller_id,demo,trade,route,approach) select id,$3,$2,'local','guide' from sellers`,
            [n, trade, mode],
          );
          await db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(a))]);
        });
      await share(db, trade, winner([t]));
      await add(4);
      await add(2, !demo);
      assert.equal(await read(), null);
      await add(1);
      assert.deepEqual(await read(), { route: 'local', approach: 'guide' });
      assert.equal((await db.query('select * from public.acquisition_votes')).rowCount, 1);
      await share(db, '');
      assert.equal(await read(), null);
    });
  } finally {
    await db.end();
  }
});
