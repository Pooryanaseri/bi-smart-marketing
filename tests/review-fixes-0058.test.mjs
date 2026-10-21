// Migration 0058 and the app fixes of the same review: t quantile, real opt-out link length,
// recommendation validation, Qini by campaign, no silent SMS sandbox in production.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
import { qini, qiniBootstrap } from '../src/lib/ml/uplift.mjs';
import { providerFromEnv } from '../scripts/lib/sms-providers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('app.t_crit: two-sided 95% t quantiles within 1% for df >= 3, z for unknown df', async () => {
  for (const [df, t] of [[3, 3.182], [5, 2.571], [10, 2.228], [30, 2.042], [1000, 1.962]]) {
    const v = Number((await q1('SELECT app.t_crit(1.959964, $1) AS v', [df])).v);
    assert.ok(Math.abs(v - t) / t < 0.01, `df ${df}: ${v} vs ${t}`);
  }
  assert.equal(Number((await q1('SELECT app.t_crit(1.959964, NULL) AS v')).v), 1.959964);
});

test('note_sms_footer: the outbox records the real link length; it only ever raises, never below 78', async () => {
  await asClaims(db, { sub: '00000000-0000-0000-0000-0000000005e0', role: 'authenticated', seller_id: A }, async () => {
    const w = async (n) => (await asRole(db, 'app_worker', () => q1('SELECT public.note_sms_footer($1) AS v', [n]))).v;
    assert.equal(await w(110), 110);
    assert.equal(await w(90), 110, 'never lowered');
    assert.equal(await w(5000), 300, 'bounded');
  });
});

test('personal recommendations are "validated" only on a McNemar win, never on a tie', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await asRole(db, 'app_worker', async () => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0c1', role: 'authenticated', seller_id: A })]);
      return q1("SELECT public.refresh_product_similarity('2026-10-01') AS r");
    })).r;
    const e = (await asRole(db, 'none', () => q1("SELECT metrics, validated FROM public.recommendation_evaluations WHERE seller_id = $1 AND as_of = '2026-10-01'", [A])));
    const b = Number(e.metrics.only_personal_hit), c = Number(e.metrics.only_popularity_hit);
    assert.ok(Number.isInteger(b) && Number.isInteger(c));
    const win = Number(e.metrics.test_customers) >= 20 && b > c && (b - c) ** 2 / (b + c) > 3.84;
    assert.equal(e.validated, win, JSON.stringify(e.metrics));
    if (Number(r.hit_rate_personal) === Number(r.hit_rate_popularity)) assert.equal(e.validated, false, 'a tie is not a win');
  });
});

test('Qini by campaign: a model that only tells campaigns apart has no uplift (pooled it looked better than random)', () => {
  let s = 7;
  const rnd = () => (s = (s * 16807) % 2147483647) / 2147483647;
  const sc = [], tr = [], y = [], st = [];
  // campaign A: 50% control, 50% buy in both arms; campaign B: 10% control, 5% buy in both arms; the score ranks A first
  for (let i = 0; i < 2000; i++) { sc.push(1 + rnd()); tr.push(rnd() < 0.5); y.push(rnd() < 0.5 ? 1 : 0); st.push('A'); }
  for (let i = 0; i < 2000; i++) { sc.push(rnd()); tr.push(rnd() < 0.9); y.push(rnd() < 0.05 ? 1 : 0); st.push('B'); }
  assert.ok(qiniBootstrap(sc, tr, y).lo > 0, 'pooled: falsely better than random');
  assert.ok(qiniBootstrap(sc, tr, y, { strata: st }).lo <= 0, 'by campaign: not better than random');
  assert.ok(Math.abs(qini(sc, tr, y, 10, st).coefficient) < 0.02);
  // a single campaign gives the same coefficient with or without strata when control shares are uniform
  const one = st.map(() => 'X');
  assert.ok(Math.abs(qini(sc.slice(0, 2000), tr.slice(0, 2000), y.slice(0, 2000)).coefficient
    - qini(sc.slice(0, 2000), tr.slice(0, 2000), y.slice(0, 2000), 10, one.slice(0, 2000)).coefficient) < 0.01);
});

test('SMS provider: production never falls back to the sandbox silently', () => {
  assert.throws(() => providerFromEnv({ NODE_ENV: 'production' }), /SMS_PROVIDER must be set/);
  assert.equal(providerFromEnv({ NODE_ENV: 'production', SMS_PROVIDER: 'sandbox' }).name, 'sandbox');
  assert.equal(providerFromEnv({}).name, 'sandbox');
});
