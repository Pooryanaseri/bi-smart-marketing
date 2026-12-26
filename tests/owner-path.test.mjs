import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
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
import { tenant } from './helpers.mjs';
import { balance, evidence } from '../src/modules/acquisition/balance.ts';
import { currentPlan } from '../src/modules/acquisition/plan.ts';
import { createRoute, items, results, retry } from '../src/modules/hub/routes.ts';

test('Existing business can cover the goal; missing margin or sparse data cannot assert coverage', () => {
  const rows = [100, 5000, 90].map((sales) => ({ sales, people: 5, profit: 10 }));
  assert.equal(balance(rows, 100, 10).covered, true);
  assert.equal(balance(rows, 125, 10).rest, 25);
  rows[0].profit = null;
  assert.equal(balance(rows, 100, 10).covered, false);
  rows[1].people = 1;
  assert.equal(balance(rows, 100, null).rest, null);
});
test('Anonymous counter observations never become buyers, prospects or consent', () =>
  sandbox(async ({ db, one, day, login }) => {
    await one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(tenant(a))]);
    for (let i = 0; i < 3; i++) {
      const r = (
        await one('select public.record_inquiry($1) r', [
          {
            channel: 'in_store',
            outcome: 'too_expensive',
            product_text: 'کالای آزمایشی صندوق',
            quoted_price: '12000',
          },
        ])
      ).r;
      assert.equal(r.customer_id, null);
      assert.equal(r.consent, 'none');
    }
    await login(a);
    const b1 = await evidence(db, day, 10, 200, 30);
    assert.ok(b1.counter.some((x) => x.product === 'کالای آزمایشی صندوق' && x.total === 3));
    await login(b);
    assert.ok(
      !(await evidence(db, day, 10, 200, 30)).counter.some((x) => x.product === 'کالای آزمایشی صندوق'),
    );
  }));
test('Gift route locks the last wallet credit, counts it once and aggregates linked spending once', () =>
  sandbox(async ({ db, one, pub, day }) => {
    const store = (await one('select public.set_storefront(true,null) code')).code;
    const product = (await items(db))[0];
    const page = await createRoute(db, product.id, 'explore', 'local', 'مزون اول', 7, {
      amount: 1,
      pct: 5,
      cap: 1,
      occasion: 'عروسی',
    });
    assert.ok(page);
    await one("select set_config('app.hub_page',$1,true)", [page]);
    const landing = async () => (await pub('select public.storefront_page($1) x', [store])).x.landing;
    const code = (await landing()).reward.code;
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
    assert.equal((await landing()).reward, null);
    const id = (
      await one("insert into public.acquisition_plans(ends,spec) values(current_date+5,'{}') returning id")
    ).id;
    const cost = async () =>
      Number(
        (
          await one(
            "select coalesce(sum(spend_entered),0) x from app.acquisition_by_channel($1::date,$1::date+1) where channel='offline'",
            [day],
          )
        ).x,
      );
    const before = await cost();
    await one(
      'update public.hub_pages set posted_at=now(),cost_plan=$1,linked_cost=true,spend=120 where id=$2',
      [id, page],
    );
    await one('update public.acquisition_plans set spent=40 where id=$1', [id]);
    assert.equal((await currentPlan(db, day, true)).spent, 160);
    await one('update public.hub_pages set spend=125 where id=$1', [page]);
    assert.equal((await currentPlan(db, day)).spent, 165);
    assert.equal(await cost(), before + 125);
    const t = (await results(db)).find((x) => x.id === page);
    assert.equal(t.issued, 1);
    assert.equal(t.requests, 1);
  }));
test('Pausing a page also closes its shared gift', () =>
  sandbox(async ({ db, one, pub }) => {
    await one('select public.set_storefront(true,null)');
    const page = await createRoute(db, (await items(db))[0].id, 'explore', 'social', 'میزبان دوم', 7, {
      amount: 1,
      pct: 0,
      cap: 5,
      occasion: '',
    });
    const code = (
      await one(
        'select l.code from public.gift_links l join public.hub_pages h on h.incentive=l.id where h.id=$1',
        [page],
      )
    ).code;
    await one('update public.hub_pages set active=false where id=$1', [page]);
    assert.equal((await pub('select public.gift_page($1) x', [code])).x.open, false);
  }));
test('One content change after a weak funnel, no recommendation before pending buyers mature', () => {
  const t = { active: true, stock: true, posted_at: 'today', spend: 0, gain: 0, forms: 20, requests: 3 };
  assert.equal(retry(t), 'friction');
  assert.equal(retry({ ...t, pending: 1 }), null);
});
import { assess, economics, revise, verdict } from '../src/modules/hub/routes.ts';
import { hosts, remember, prepare, kit } from '../src/modules/hub/hosts.ts';
import { coach } from '../src/lib/acquisition-plan.ts';
test('Live capacity overrides an old acquisition allocation and open enquiries reduce the daily ask', () => {
  const s = {
    ticket: 30000000,
    revenue: 300000000,
    profit: 0,
    unit: 5000000,
    risk: 500000,
    budget: 20000000,
    contact: 5,
    convert: 20,
    duration: 30,
  };
  const f = {
    sales: 0,
    gain: 0,
    buyers: 0,
    costMissing: false,
    waiting: 0,
    price: 0,
    stock: 0,
    people: 0,
    mature: 0,
    matureBuyers: 0,
    anonymous: 0,
  };
  const cap = balance(Array(3).fill({ sales: 16000000, profit: 3000000, people: 12 }), 15000000, 2000000);
  const stop = coach(s, f, 10, 0, 0, cap);
  assert.equal(stop.daily, 0);
  assert.equal(stop.views, 0);
  assert.equal(stop.achieved, false);
  assert.match(stop.action, /پوشش/);
  const short = { ...cap, covered: false, rest: 30000000 };
  assert.equal(coach(s, f, 10, 0, 0, short).liveNeed, 1);
  assert.equal(coach(s, { ...f, pipeline: 5 }, 10, 0, 0, short).daily, 0);
  assert.equal(coach(s, f, 10, 0, 0, { ...short, rest: null }).daily, 0);
});
test('One bottleneck for report and studio, wait for the real window and avoid double deductions', () => {
  const t = {
    active: true,
    stock: true,
    posted_at: 'today',
    days: 30,
    window_days: 30,
    views: 100,
    forms: 18,
    requests: 4,
    pending: 0,
    buyers: 0,
    spend: 0,
    gain: 0,
  };
  assert.equal(retry(t), 'friction');
  assert.match(verdict(t), /فرم/);
  assert.equal(assess({ ...t, days: 2, pending: 12, spend: 1000 }).status, 'pending');
  assert.equal(assess({ ...t, days: 14 }).status, 'early');
  const e = economics({
    ...t,
    gain: 1000,
    spend: 100,
    used: 300,
    remaining: 50,
    expired: 40,
    creative: 50,
    credit: 10,
    commission: 80,
    paid: 50,
    returnCost: 20,
  });
  assert.equal(e.net, 740);
  assert.equal(e.safe, 690);
});
test('Owner host list is private. Permission required, revision is atomic and never copies financial commitments', () =>
  sandbox(async ({ db, login, one }) => {
    await one('select public.set_storefront(true,null)');
    await remember(db, '', 'local', 'مزون آزمایش', 'candidate', '2030-01-01', '');
    const host = (await hosts(db))[0];
    const list = await items(db),
      p = list[0];
    assert.equal(
      kit(list, [{ product: p.name, total: 12, reason: 'too_expensive' }], 'trust', []).kind,
      'compare',
    );
    assert.equal(await prepare(db, host.id, p.id, 'trust', 7), null);
    await login(b);
    assert.equal((await hosts(db)).length, 0);
    await one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(tenant(a))]);
    assert.equal((await hosts(db)).length, 0);
    await login(a);
    await remember(db, host.id, '', '', 'agreed', '', '');
    const id = await prepare(db, host.id, p.id, 'trust', 7, { amount: 1, pct: 2, cap: 2, occasion: 'عروسی' });
    await one(
      "update public.hub_pages set posted_at=now()-interval '10 days',spend=10,creative_cost=10,credit_cost=5 where id=$1",
      [id],
    );
    await asRole(db, 'none', () =>
      db.query(
        "insert into public.hub_visits(page,seller_id,token,started,arm,source_key,opened) select $1,$2,gen_random_uuid(),now()-interval '8 days','a','local',true from generate_series(1,35)",
        [id, a],
      ),
    );
    const original = (await results(db)).find((t) => t.id === id);
    const next = await revise(db, id);
    assert.ok(next);
    assert.equal(await revise(db, id), null);
    const rows = await results(db);
    const newer = rows.find((t) => t.id === next);
    assert.equal(newer.title, original.title);
    assert.equal(newer.brief, 'friction');
    assert.equal(newer.prior_route, id);
    assert.equal(newer.incentive, null);
    assert.equal(newer.posted_at, null);
    assert.equal(rows.find((t) => t.id === id).active, false);
  }));
