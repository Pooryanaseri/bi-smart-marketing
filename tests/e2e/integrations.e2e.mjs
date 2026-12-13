// The outside services end to end, against stand-ins that record what the app sends (no real gateway or bot is
// called): Zarinpal's verify through the built app's /billing/callback over real HTTP, and the owner's morning message
// through the nightly sender to a Bale stand-in. Run after `npm run build` with a throwaway, seeded database (CI):
// DATABASE_URL (setup), RUNTIME_DATABASE_URL (the app), JOBS_DATABASE_URL (the job); writes here are committed.
//   npm run test:integrations
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { randomBytes, randomUUID } from 'node:crypto';
import pg from 'pg';
import { seedUuid } from '../../scripts/seed.mjs';
import { baleProvider } from '../../src/lib/bale.mjs';
import { zarinpal } from '../../src/lib/billing.mjs';
import { runSeller } from '../../scripts/jobs/notify-owner.mjs';
import { providerFromEnv } from '../../scripts/lib/sms-providers.mjs';

const PORT = 3710 + Math.floor(Math.random() * 200);
const APP = `http://127.0.0.1:${PORT}`;
const A = seedUuid('seller:negarin');
const MERCHANT = '11111111-2222-3333-4444-555555555555';
let server, mock, mockUrl, db;
const seen = { zarinpal: [], bale: [] };

// the stand-ins: Zarinpal v4 (request / verify) and Bale's sendMessage, each recording its calls
function startMock() {
  return new Promise((resolve) => {
    mock = createServer(async (req, res) => {
      let body = '';
      for await (const c of req) body += c;
      const json = body ? JSON.parse(body) : null;
      const send = (o) => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify(o)); };
      if (req.url === '/pg/v4/payment/request.json') { seen.zarinpal.push({ path: 'request', json }); return send({ data: { code: 100, authority: `A${'0'.repeat(26)}${Date.now() % 1e9}` }, errors: [] }); }
      if (req.url === '/pg/v4/payment/verify.json') {
        seen.zarinpal.push({ path: 'verify', json });
        if (String(json.authority).endsWith('FAIL')) return send({ data: [], errors: { code: -51, message: 'failed' } });
        return send({ data: { code: 100, ref_id: 987654 }, errors: [] });
      }
      if (/^\/bot[^/]+\/sendMessage$/.test(req.url)) { seen.bale.push({ path: req.url, json }); return send({ ok: true, result: { message_id: 77 } }); }
      res.statusCode = 404; res.end('{}');
    }).listen(0, '127.0.0.1', () => { mockUrl = `http://127.0.0.1:${mock.address().port}`; resolve(); });
  });
}

/** As an authenticated member in the database (committed: the app must see it). */
async function asMember(fn, sub = seedUuid('user:negarin:owner'), seller_role = 'owner') {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub, role: 'authenticated', seller_id: A, seller_role })]);
    const r = await fn();
    await db.query('COMMIT');
    return r;
  } catch (e) { await db.query('ROLLBACK'); throw e; }
}
/** A pending payment with the gateway's ticket, as billing_start and the request step leave it. */
async function pendingPayment(authority) {
  return asMember(async () => {
    const p = (await db.query("SELECT public.billing_start('assisted_quarter', 3, 'zarinpal', $1) AS r", [randomUUID()])).rows[0].r;
    await db.query('SELECT public.billing_set_authority($1, $2)', [p.id, authority]);
    return p;
  });
}

before(async () => {
  for (const v of ['DATABASE_URL', 'RUNTIME_DATABASE_URL', 'JOBS_DATABASE_URL']) if (!process.env[v]) throw new Error(`${v} is required (a throwaway, seeded database)`);
  await startMock();
  db = new pg.Client({ connectionString: process.env.DATABASE_URL });
  await db.connect();
  server = spawn(process.execPath, ['node_modules/next/dist/bin/next', 'start', '-p', String(PORT), '-H', '127.0.0.1'], {
    env: { ...process.env, JWT_SECRET: randomBytes(32).toString('hex'), SUPABASE_URL: '', NODE_ENV: 'production', DEV_LOGIN_ENABLED: 'false',
           BILLING_GATEWAY: 'zarinpal', ZARINPAL_MERCHANT_ID: MERCHANT, ZARINPAL_BASE_URL: mockUrl, APP_BASE_URL: APP },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let log = '';
  server.stdout.on('data', (d) => { log += d; });
  server.stderr.on('data', (d) => { log += d; });
  for (let i = 0; i < 120; i++) {
    try { await fetch(`${APP}/login`); return; } catch { await new Promise((r) => setTimeout(r, 500)); }
  }
  throw new Error(`server did not start:\n${log}`);
});
after(async () => { server?.kill('SIGTERM'); mock?.close(); await db?.end(); });

test('Zarinpal: the request step sends the database\'s amount in rial with the merchant and the callback address', async () => {
  const gw = zarinpal({ merchantId: MERCHANT, baseUrl: mockUrl });
  const r = await gw.request(150_000_000, 'اشتراک ۳ ماهه', `${APP}/billing/callback`);
  assert.equal(r.ok, true);
  assert.match(r.payUrl, new RegExp(`^${mockUrl}/pg/StartPay/A0+`));
  const sent = seen.zarinpal.at(-1).json;
  assert.deepEqual([sent.merchant_id, sent.amount, sent.currency, sent.callback_url], [MERCHANT, 150_000_000, 'IRR', `${APP}/billing/callback`]);
});

test('Zarinpal: the payer comes back -> the app verifies the stored amount -> paid, then activated by support exactly once', async () => {
  const auth = `A${randomBytes(12).toString('hex')}OK`;
  const p = await pendingPayment(auth);
  const before = (await db.query('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A])).rows[0]?.paid_until ?? null;
  const res = await fetch(`${APP}/billing/callback?Authority=${auth}&Status=OK`, { redirect: 'manual' });
  assert.equal(res.status, 303);
  assert.match(res.headers.get('location'), /\/billing\?pay=paid$/);
  const v = seen.zarinpal.filter((x) => x.path === 'verify' && x.json.authority === auth);
  assert.equal(v.length, 1);
  assert.deepEqual([v[0].json.merchant_id, v[0].json.amount], [MERCHANT, Number(p.amount_rial)], 'verified with the amount in the database, never the browser\'s');
  const paid = (await db.query('SELECT status, ref_id, awaiting_activation, covers_from FROM public.billing_payments WHERE id=$1', [p.id])).rows[0];
  assert.deepEqual(paid, { status: 'paid', ref_id: '987654', awaiting_activation: true, covers_from: null });
  assert.deepEqual((await db.query('SELECT paid_until FROM public.subscriptions WHERE seller_id=$1', [A])).rows[0]?.paid_until ?? null, before);
  const supporter = await asMember(async () => (await db.query("SELECT public.team_invite($1,'support') AS id", [randomUUID()+'@example.test'])).rows[0].id);
  const activate = () => asMember(async () => (await db.query('SELECT public.support_activate_subscription($1) AS ends', [p.id])).rows[0].ends, supporter, 'support');
  const first = await activate();
  assert.ok(first);
  assert.deepEqual(await activate(), first);
  const row = (await db.query('SELECT status, ref_id, covers_from IS NOT NULL AS covers FROM public.billing_payments WHERE id = $1', [p.id])).rows[0];
  assert.deepEqual([row.status, row.ref_id, row.covers], ['paid', '987654', true]);
  const until = (await db.query('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A])).rows[0].paid_until;
  assert.ok(!before || new Date(until) > new Date(before));
  // the gateway sends the payer back a second time: no second verify, no second term
  const again = await fetch(`${APP}/billing/callback?Authority=${auth}&Status=OK`, { redirect: 'manual' });
  assert.match(again.headers.get('location'), /pay=paid$/);
  assert.equal(seen.zarinpal.filter((x) => x.path === 'verify' && x.json.authority === auth).length, 1);
  assert.equal(String((await db.query('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A])).rows[0].paid_until), String(until));
});

test('Zarinpal: a refused verify or a cancelled payment -> failed, nothing extended; an unknown ticket -> unknown', async () => {
  const bad = `A${randomBytes(12).toString('hex')}FAIL`;
  const p = await pendingPayment(bad);
  const r1 = await fetch(`${APP}/billing/callback?Authority=${bad}&Status=OK`, { redirect: 'manual' });
  assert.match(r1.headers.get('location'), /pay=failed$/);
  assert.equal((await db.query('SELECT status FROM public.billing_payments WHERE id = $1', [p.id])).rows[0].status, 'failed');
  const cancelled = `A${randomBytes(12).toString('hex')}NO`;
  const q = await pendingPayment(cancelled);
  const calls = seen.zarinpal.length;
  const r2 = await fetch(`${APP}/billing/callback?Authority=${cancelled}&Status=NOK`, { redirect: 'manual' });
  assert.match(r2.headers.get('location'), /pay=failed$/);
  assert.equal(seen.zarinpal.length, calls, 'a cancelled payment is not verified');
  assert.equal((await db.query('SELECT status FROM public.billing_payments WHERE id = $1', [q.id])).rows[0].status, 'failed');
  const r3 = await fetch(`${APP}/billing/callback?Authority=Aunknown0000ticket&Status=OK`, { redirect: 'manual' });
  assert.match(r3.headers.get('location'), /pay=unknown$/);
});

test('Bale: the morning message reaches the owner\'s chat, with the recovery quota when the goal is behind; recorded', async () => {
  const day = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  await db.query(`INSERT INTO public.messaging_settings (seller_id, owner_notify_enabled, owner_brief_enabled, owner_bale_chat_id) VALUES ($1, true, true, '4242')
    ON CONFLICT (seller_id) DO UPDATE SET owner_notify_enabled = true, owner_brief_enabled = true, owner_bale_chat_id = '4242'`, [A]);
  await db.query("SET session_replication_role = 'replica'");   // a goal that is far behind, for the recovery line
  await db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
    VALUES ($1, 1, $2::date - 10, $2::date + 19, 1e11, 1, 1, '{}')
    ON CONFLICT (seller_id, horizon_months, month_start) DO UPDATE SET target_profit = 1e11`, [A, day]);
  // one digest a day: a rerun on the same throwaway database sends today's again
  await db.query('DELETE FROM public.owner_notifications WHERE seller_id = $1 AND day = $2', [A, day]);
  await db.query("SET session_replication_role = 'origin'");
  const jobs = new pg.Client({ connectionString: process.env.JOBS_DATABASE_URL });
  await jobs.connect();
  try {
    const r = await runSeller(jobs, A, day, {
      provider: providerFromEnv({ SMS_PROVIDER: 'sandbox' }, { purpose: 'service' }), baseUrl: APP,
      bale: baleProvider({ token: 'TESTTOKEN', baseUrl: mockUrl }),
    });
    assert.equal(r.sent, true);
  } finally { await jobs.end(); }
  const m = seen.bale.at(-1);
  assert.equal(m.path, '/botTESTTOKEN/sendMessage');
  assert.equal(String(m.json.chat_id), '4242');
  assert.match(m.json.text, /سهمیه جبران امروز/);
  assert.match(m.json.text, new RegExp(`بررسی: ${APP}`));
  const n = (await db.query(`SELECT provider, status, provider_message_id, text FROM public.owner_notifications WHERE seller_id = $1 ORDER BY created_at DESC LIMIT 1`, [A])).rows[0];
  assert.deepEqual([n.provider, n.status, n.provider_message_id], ['bale', 'sent', '4242:77'], 'recorded as sent through Bale with chat:message id');
  assert.match(n.text, /سهمیه جبران امروز/);
});
