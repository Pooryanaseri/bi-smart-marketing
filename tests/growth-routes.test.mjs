import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
import { details } from '../src/modules/hub/data.ts';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
async function sandbox(fn) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const one = async (s, v) => (await db.query(s, v)).rows[0];
      const login = (x) =>
        one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(x ? ownerOf(x) : {})]);
      const pub = async (s, v) => {
        await login(null);
        const r = await asRole(db, 'app_public_actions', () => one(s, v));
        await login(a);
        return r;
      };
      const day = (await one('select (now() at time zone app.business_tz())::date::text d')).d;
      await fn({ one, login, pub, day, db });
    });
  } finally {
    await db.end();
  }
}
test('Both stores agree on the pilot, prevent over-commitment and stop gifts at the cap', () =>
  sandbox(async ({ one, login, pub, db, day }) => {
    for (const x of [a, b]) {
      await login(x);
      await one(
        "insert into public.hub_directory(label,city,trade,wanted,visible,capacity) values('فروشگاه','تهران','گل','هدیه',true,1)",
      );
    }
    const d = (
      await one(
        "insert into public.hub_deals(partner,pct,amount,gift_limit,placement) values($1,10,1,1,'کارت کنار صندوق') returning id",
        [a],
      )
    ).id;
    const accept = async () => (await one('select public.hub_decide($1,true) r', [d])).r;
    assert.equal(await accept(), 'stale');
    await login(a);
    await one('update public.hub_directory set capacity=0 where seller_id=$1', [a]);
    assert.equal(await accept(), 'margin');
    await one('update public.hub_directory set capacity=1 where seller_id=$1', [a]);
    assert.equal(await accept(), 'active');
    const code = (await one('select code from public.hub_deals where id=$1', [d])).code;
    const key = (s) => createHash('sha256').update(s).digest('hex');
    for (const phone of ['09351119998', '09351119997'])
      await pub('select public.gift_request_code($1,$2,$3,null)', [code, key(phone), key(phone + '1')]);
    const claim = async (phone) =>
      (
        await pub('select public.claim_gift($1,$2,$3,$4,null,false) r', [
          code,
          phone,
          key(phone),
          key(phone + '1'),
        ])
      ).r.status;
    assert.equal(await claim('09351119998'), 'gifted');
    assert.equal(await claim('09351119997'), 'closed');
    const issuer = (await details(db, day, 1)).deals.find((x) => x.id === d);
    assert.equal(issuer.issued, 1);
    assert.equal(issuer.people, 1);
    await login(b);
    const ref = (await details(db, day, 1)).deals.find((x) => x.id === d);
    assert.equal(ref.issued, 1);
    assert.equal(ref.net_profit, null);
  }));
import { items, createRoute, results, verdict, recommend } from '../src/modules/hub/routes.ts';
import { diagnose, draft } from '../src/modules/studio/brief.ts';
import { signals } from '../src/modules/hub/signals.ts';
test('Measured route uses a real item, avoids duplicates and credits one first purchase', () =>
  sandbox(async ({ db, one, pub, login, day }) => {
    const code = (await one('select public.set_storefront(true,null) code')).code;
    const p = (await items(db))[0];
    assert.ok(p);
    const page = await createRoute(db, p.id, 'explore', 'local', 'نمایشگاه', 7);
    assert.ok(page);
    assert.equal(await createRoute(db, p.id, 'explore', 'local', 'نمایشگاه', 7), null);
    assert.equal(await createRoute(db, p.id, 'explore', 'local', 'نام', 90), null);
    const other = await createRoute(db, p.id, 'trust', 'social', 'همکار', 14);
    await one("select set_config('app.hub_page',$1,true)", [page]);
    assert.equal((await pub('select public.storefront_page($1) x', [code])).x.landing.focus, p.id);
    const ask = () =>
      pub("select public.storefront_request($1,$2,'09128085555','test',false,null) r", [code, p.id]);
    assert.equal((await ask()).r, 'sent');
    await asRole(db, 'none', () =>
      db.query(
        "update public.inquiries set created_at=now()-interval '1 minute' where id in(select inquiry_id from public.storefront_requests where hub_page=$1)",
        [page],
      ),
    );
    await one("select set_config('app.hub_page',$1,true)", [other]);
    assert.equal((await ask()).r, 'sent');
    const person = (
      await one(
        'select q.customer_id from public.inquiries q join public.storefront_requests r on r.inquiry_id=q.id where r.hub_page=$1',
        [page],
      )
    ).customer_id;
    await one(
      "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select $1,gen_random_uuid()::text,'completed',500000,500000,100000,now() from generate_series(1,2)",
      [person],
    );
    const r = await results(db);
    assert.equal(r.find((x) => x.id === page).buyers, 0);
    const last = r.find((x) => x.id === other);
    assert.deepEqual([last.requests, last.buyers, last.sales, last.gain], [1, 1, 500000, null]);
    assert.ok((await signals(db)).reason);
    assert.ok((await details(db, day, 2)).pages.length >= 2);
    await login(b);
    assert.equal(
      (await results(db)).some((x) => x.id === page),
      false,
    );
    assert.equal(await createRoute(db, p.id, 'trust', 'community', 'گروه', 7), null);
  }));
test('Bottlenecks select measurable messages and avoid invented alternatives', () => {
  const s = { people: 20, buyers: 5, price: 8, stock: 1, views: 80, forms: 18, sent: 15 };
  assert.equal(diagnose(s).issue, 'compare');
  assert.equal(diagnose({ ...s, stock: 10, price: 0 }).issue, 'substitute');
  assert.equal(diagnose({ ...s, price: 1, sent: 2 }).issue, 'friction');
  assert.equal(diagnose({ ...s, price: 1, forms: 4 }).issue, 'attention');
  assert.equal(diagnose({ ...s, price: 1, buyers: 1 }).issue, 'trust');
  const p = { id: 'a', price: 100, name: 'انگشتر', category: 'طلا', stock: 1 };
  const low = { ...p, id: 'b', price: 80, name: 'پلاک' };
  assert.equal(draft('compare', p, [{ ...low, stock: 0 }], 'instagram', '').pair, null);
  assert.equal(draft('compare', p, [low], 'instagram', '').pair, 'b');
  assert.equal(draft('explore', { ...p, stock: 0 }, [], 'telegram', ''), null);
});
test('Do not promote a loss, no-data channel or paused item as a winner', () => {
  const row = {
    route: 'local',
    active: true,
    posted_at: 'today',
    stock: true,
    days: 10,
    gain: 10,
    spend: 30,
    requests: 20,
    buyers: 6,
    newcomers: 5,
    pending: 0,
  };
  assert.match(verdict(row), /متوقف/);
  assert.notEqual(recommend([row], false).route, 'local');
  assert.match(verdict({ ...row, gain: null }), /بهای/);
  assert.equal(recommend([{ ...row, route: 'social', gain: 100 }], false).route, 'social');
});
