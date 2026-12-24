// The outside services end to end, against stand-ins that record what the app sends (no real gateway or bot is
// called): retired callback through the built app's /billing/callback over real HTTP, and the owner's morning message
// through the nightly sender to a Bale stand-in. Run after `npm run build` with a throwaway, seeded database (CI):
// DATABASE_URL (setup), RUNTIME_DATABASE_URL (the app), JOBS_DATABASE_URL (the job); writes here are committed.
//   npm run test:integrations
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { randomBytes } from 'node:crypto';
import pg from 'pg';
import { seedUuid } from '../../scripts/seed.mjs';
import { baleProvider } from '../../src/lib/bale.mjs';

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

test('retired payment callbacks cannot contact the gateway or activate a subscription',async()=>{
  for(const status of ['OK','NOK']) {
    const response=await fetch(APP+'/billing/callback?Authority=retired&Status='+status);
    assert.equal(response.status,410);
  }
  assert.deepEqual(seen.zarinpal,[]);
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
