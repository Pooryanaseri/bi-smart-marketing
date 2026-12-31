// REST API v1 end to end (PDF §20): the built app (`next start`) over real HTTP.
// Run after `npm run build` with RUNTIME_DATABASE_URL pointing at a throwaway, seeded
// database (CI): writes here are committed. A random JWT_SECRET is made per run.
//   npm run test:api
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { signHs256 } from '../../src/lib/session-tokens.mjs';
import { seedUuid } from '../../scripts/seed.mjs';

const PORT = 20000 + Math.floor(Math.random() * 20000);
const BASE = `http://127.0.0.1:${PORT}/api/v1`;
const SECRET = randomBytes(32).toString('hex');
const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let server;
let serverErrors = '';

const token = (seller, key, role) => signHs256({
  sub: seedUuid(`user:${key}:${role}`), role: 'authenticated', aud: 'authenticated', iss: 'api-e2e',
  seller_id: seller, ...(role === 'owner' ? { seller_role: 'owner' } : {}),
  iat: Math.floor(Date.now() / 1000), exp: Math.floor(Date.now() / 1000) + 3600,
}, SECRET);
const OWNER = token(A, 'negarin', 'owner');
const STAFF = token(A, 'negarin', 'staff');
const OWNER_B = token(B, 'arian', 'owner');

async function call(method, path, { tok = OWNER, body, key = randomUUID(), headers = {} } = {}) {
  const res = await fetch(BASE + path, {
    method,
    headers: { ...(tok ? { authorization: `Bearer ${tok}` } : {}), ...(method !== 'GET' && key ? { 'idempotency-key': key } : {}),
               ...(body ? { 'content-type': 'application/json' } : {}), ...headers },
    body: body ? JSON.stringify(body) : undefined,
  });
  return { status: res.status, headers: res.headers, json: await res.json().catch(() => null) };
}

before(async () => {
  if (!process.env.RUNTIME_DATABASE_URL) throw new Error('RUNTIME_DATABASE_URL is required (a throwaway, seeded database)');
  server = spawn(process.execPath, ['node_modules/next/dist/bin/next', 'start', '-p', String(PORT), '-H', '127.0.0.1'], {
    env: { ...process.env, JWT_SECRET: SECRET, SUPABASE_URL: '', ANALYTICS_AS_OF: '2026-10-01', RATE_LIMIT_PER_MIN: '1000', ASSISTANT_RATE_PER_MIN: '100', ASSISTANT_LLM_ENABLED: 'true', ASSISTANT_API_KEY: 'local-fixture', ASSISTANT_BASE_URL: 'http://127.0.0.1:1',
           NODE_ENV: 'production', DEV_LOGIN_ENABLED: 'false' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let log = '';
  server.stdout.on('data', (d) => { log += d; });
  server.stderr.on('data', (d) => { log += d; serverErrors = (serverErrors + d).slice(-4000); });
  for (let i = 0; i < 120; i++) {
    try { await fetch(`http://127.0.0.1:${PORT}/login`); return; } catch { await new Promise((r) => setTimeout(r, 500)); }
  }
  throw new Error(`server did not start:\n${log}`);
});
after(() => server?.kill('SIGTERM'));

test('no token: 401; a forged token: 401', async () => {
  assert.equal((await call('GET', '/customers', { tok: null })).status, 401);
  const forged = signHs256({ sub: seedUuid('user:negarin:owner'), role: 'authenticated', aud: 'authenticated', seller_id: A, seller_role: 'owner',
    exp: Math.floor(Date.now() / 1000) + 600 }, randomBytes(32).toString('hex'));   // a key the server does not know
  assert.equal((await call('GET', '/customers', { tok: forged })).status, 401);
});

test('customers: a seller sees only its own; another seller\'s customer is 404', async () => {
  const mine = await call('GET', '/customers?limit=200', { tok: STAFF });
  assert.equal(mine.status, 200);
  assert.ok(mine.json.data.customers.length > 0);
  assert.ok(mine.json.data.customers.every((c) => c.code.startsWith('NG-')), 'only negarin codes');
  const theirs = (await call('GET', '/customers?limit=1', { tok: OWNER_B })).json.data.customers[0];
  assert.equal((await call('GET', `/customers/${theirs.id}`, { tok: STAFF })).status, 404);
  assert.equal((await call('GET', '/customers/not-a-uuid')).status, 404);
  const one = mine.json.data.customers[0];
  const detail = await call('GET', `/customers/${one.id}`);
  assert.equal(detail.json.data.customer.code, one.code);
  assert.ok('wallet_balance' in detail.json.data.customer);
  assert.equal((await call('GET', `/customers/${one.id}/recommendations`)).status, 200);
});

test('analytics: every endpoint answers with evidence-bearing data for the pinned day', async () => {
  for (const p of ['rfm', 'segments', 'profitability', 'forecast', 'inventory', 'market-basket', 'campaign-effectiveness', 'benchmark', 'kpi', 'price-sensitivity']) {
    const r = await call('GET', `/analytics/${p}`, { tok: OWNER });
    assert.equal(r.status, 200, `${p}: ${JSON.stringify(r.json)}`);
  }
  const profitability = (await call('GET', '/analytics/profitability?days=30', { tok: OWNER })).json.data;
  assert.equal(profitability.as_of, '2026-10-01');
  assert.ok(profitability.summary.current && profitability.summary.previous);
  assert.equal(typeof profitability.summary.current.revenue, 'number');
  assert.equal(typeof profitability.summary.current.net_profit, 'number');
  const k = (await call('GET', '/analytics/kpi?days=30')).json.data.kpi;
  assert.ok(k.profit.net_profit.available && k.profit.cac.available === false && k.profit.cac.reason);
  assert.equal((await call('GET', '/analytics/kpi?days=0')).status, 422);
  const seg = (await call('GET', '/analytics/segments')).json.data;
  assert.equal(seg.as_of, '2026-10-01');
  assert.ok(seg.segments.some((s) => s.segment === 'At Risk'));
  assert.ok(Array.isArray(seg.market_segments));
  const tour = (await call('GET', '/analytics/segments?market=local&limit=5')).json.data;
  assert.ok(Array.isArray(tour.customers) && tour.customers.every((c) => c.market_segment === 'local' && c.evidence));
  assert.equal((await call('GET', '/analytics/segments?market=nomad')).status, 422);
  // «کیمیاگر»: without a model (the default) the rule mode answers from the same tools; read-only, no key needed
  const chat = await call('POST', '/assistant/chat', { body: { message: 'به کی زنگ بزنم؟', input: { mode: 'voice', transcript_confidence: 0.9 } }, key: null });
  assert.equal(chat.status, 200);
  assert.equal(chat.json.data.mode, 'rules');
  assert.deepEqual(chat.json.data.tools, ['who_to_call']);
  assert.equal(chat.json.data.input_mode, 'voice');
  assert.ok(chat.json.data.reply && chat.json.data.speak.lang === 'fa-IR');
  for (const [message, tool, expected] of [
    ['چند مشتری جدید در ۳۰ روز اخیر داشتم؟', 'sales_report', Number(profitability.summary.current.new_customers).toLocaleString('fa-IR')],
    ['نرخ خرید دوم چقدر است؟', 'performance', 'نرخ خرید دوم'],
    ['کدام مشتری‌ها هنوز خرید دوم نکردند؟', 'single_purchase', 'دقیقاً یک خرید'],
    ['چی سفارش بدم؟', 'what_to_order', null],
    ['فروش «NG-P01» این ماه چقدر بود؟','product_sales','فاکتورهای تکمیل‌شده'],
    ['کدام کالاها پرفروش هستند؟', 'product_ranking', 'تعداد فروش'],
    ['موجودی «missing-assistant-product-271828» چقدره؟', 'product_lookup', 'پیدا نکردم'],
    ['فروش ۷ روز اخیر را با ۳۰ روز اخیر مقایسه کن', 'sales_report', 'هم‌پوشانی'],
  ]) {
    const result = await call('POST', '/assistant/chat', { body: { message }, key: null });
    assert.equal(result.status, 200, message);
    assert.deepEqual(result.json.data.tools, [tool]);
    if (expected) assert.ok(result.json.data.reply.includes(expected), result.json.data.reply);
  }
  const goals = await call('POST', '/assistant/chat', { tok: OWNER, body: { message: 'چقدر تا هدف فروش سه ماهه مانده؟' }, key: null });
  assert.equal(goals.status, 200);
  assert.deepEqual(goals.json.data.tools, ['goal_progress']);
  assert.ok(goals.json.data.reply.indexOf('درآمد فروش') >= 0);
  assert.ok(goals.json.data.reply.indexOf('سود ثبت‌شده') > goals.json.data.reply.indexOf('درآمد فروش'));
  assert.equal(goals.json.data.actions[0].href, '/goal?h=3');
  // where to act: a call link per listed customer and the call list, built on the server
  assert.ok(Array.isArray(chat.json.data.actions));
  assert.ok(chat.json.data.actions.every((x) => x.href.startsWith('tel:') || x.href.startsWith('/')), JSON.stringify(chat.json.data.actions));
  assert.equal((await call('POST', '/assistant/chat', { body: { message: '' }, key: null })).status, 422);
  assert.equal((await call('POST', '/assistant/chat', { tok: STAFF, body: { message: 'سلام', audio: { mime: 'audio/webm', base64: 'AA==' } }, key: null })).json.error.code, 'transcription_not_configured');
  assert.equal((await call('POST', '/assistant/chat', { tok: null, body: { message: 'سلام' }, key: null })).status, 401);
  const rfm = (await call('GET', '/analytics/rfm?segment=VIP&limit=5')).json.data;
  assert.ok(rfm.customers.every((c) => c.segment === 'VIP' && c.evidence));
  assert.equal((await call('GET', '/analytics/rfm?as_of=yesterday')).status, 422);
  for (const p of ['dead-stock', 'restock-alerts', 'velocity']) assert.equal((await call('GET', `/inventory/${p}`)).status, 200, p);
  assert.equal((await call('GET', '/referrals?status=review')).status, 200);
  const tiers = (await call('GET', '/loyalty/tiers')).json.data.tiers;
  assert.deepEqual(tiers.map((t) => t.code), ['bronze', 'silver', 'gold'], 'the CI loyalty job created the default tiers');
  const models = (await call('GET', '/models', { tok: OWNER })).json.data;
  assert.ok(models.runs.some((r) => r.run_type === 'score'), 'the CI scoring job ran');
  const churn = (await call('GET', '/analytics/churn?limit=5')).json.data.predictions;
  assert.ok(churn.length > 0 && churn.every((p, i) => i === 0 || p.probability <= churn[i - 1].probability));
  assert.equal((await call('GET', `/customers/${churn[0].customer_id}/churn`)).json.data.churn.probability, churn[0].probability);
  assert.equal((await call('GET', `/customers/${churn[0].customer_id}/churn`, { tok: OWNER_B })).status, 404, 'another seller sees no prediction');
  assert.equal((await call('GET', '/analytics/churn?min_probability=2')).status, 422);
  const clv = (await call('GET', '/analytics/predictions?model=clv_180d&limit=5')).json.data.predictions;
  assert.ok(clv.length > 0 && clv.every((p) => p.probability === null && p.predicted_value >= 0));
  const preds = (await call('GET', `/customers/${clv[0].customer_id}/predictions`)).json.data.predictions;
  assert.deepEqual(Object.keys(preds).sort(), ['churn_logreg', 'clv_180d', 'next_purchase_30d']);
  assert.equal((await call('GET', '/analytics/predictions?model=nope')).status, 422);
  const sf = (await call('GET', '/analytics/sales-forecast?scope=seller')).json.data;
  assert.ok(sf.forecast.forecasts.length > 0 && sf.forecast.backtests.some((b) => b.chosen), 'the CI forecast job ran');
  assert.ok(sf.forecast.forecasts.every((f) => f.lo <= f.yhat && f.yhat <= f.hi));
  assert.equal((await call('GET', '/analytics/sales-forecast?scope=planet')).status, 422);
  const seas = (await call('GET', '/analytics/seasonality')).json.data;
  const up = (await call('GET', '/analytics/uplift?dimension=objective', { tok: OWNER })).json.data;
  assert.ok(Array.isArray(up.strata) && Array.isArray(up.expectation_vs_realized));
  assert.ok(up.strata.every((r) => ['profitable', 'unprofitable', 'uncertain', 'insufficient'].includes(r.verdict)));
  assert.equal((await call('GET', '/analytics/uplift?dimension=nope')).status, 422);
  assert.equal((await call('GET', '/corrections', { tok: OWNER })).status, 200);
  assert.equal((await call('POST', `/corrections/${randomUUID()}/decide`, { tok: STAFF, body: { approve: true } })).status, 403);
  assert.equal((await call('POST', `/corrections/${randomUUID()}/decide`, { body: { approve: true } })).status, 404);
  // competitor alert path (PDF §21 E2E): track, record a cheaper price, see the alert; our price never changes
  const anyProduct = (await call('GET', '/inventory/velocity')).json.data.products?.[0];
  if (anyProduct) {
    const pid = anyProduct.product_id;
    const tr = await call('POST', '/competitors/tracked-products', { tok: OWNER, body: { product_id: pid, competitor_name: `رقیب ${randomUUID().slice(0, 6)}` } });
    assert.equal(tr.status, 201, JSON.stringify(tr.json));
    const tid = tr.json.data.tracking.tracking_id;
    assert.equal((await call('POST', `/competitors/${tid}/prices`, { tok: OWNER, body: { price: 1000, availability: 'in_stock' } })).status, 201);
    const al = (await call('GET', '/competitors/alerts', { tok: OWNER })).json.data.alerts.find((x) => x.tracking_id === tid);
    assert.equal(al.alert, 'competitor_lower');
    assert.ok(['service_perk', 'bundle', 'price_review'].includes(al.recommendation));
    assert.equal((await call('POST', `/competitors/${tid}/check`, { tok: OWNER })).status, 409, 'a manual source has no automatic check');
    assert.equal((await call('POST', '/competitors/tracked-products', { body: { product_id: pid, competitor_name: 'x', source: 'fixture', source_url: 'http://insecure.test/p' } })).status, 422);
    assert.equal((await call('POST', '/competitors/crawler/disable', { tok: OWNER })).status, 200);
    const cfg = { url_template: 'https://api.example.test/v1/{identifier}', auth: { type: 'header', name: 'X-Api-Key', secret_env: 'COMPETITOR_E2E_KEY' }, price_path: 'price' };
    assert.equal((await call('POST', '/competitors/connectors', { tok: STAFF, body: { source: 'e2e_api', config: cfg } })).status, 403);
    assert.equal((await call('POST', '/competitors/connectors', { body: { source: 'e2e_api', config: { ...cfg, api_key: 'secret' } } })).status, 422, 'no secret in the config');
    const on = await call('POST', '/competitors/connectors', { body: { source: 'e2e_api', config: cfg, enabled: true, legal_attestation: 'API رسمی؛ قوانین استفاده بررسی شد؛ ۶ درخواست در دقیقه.' } });
    assert.equal(on.status, 200, JSON.stringify(on.json));
    assert.equal((await call('GET', '/competitors/connectors')).json.data.connectors.find((c) => c.source === 'e2e_api').enabled, true);
    assert.equal((await call('POST', '/competitors/crawler/disable')).json.data.result.disabled_connectors, 1);
  }
  const bd = (await call('GET', '/analytics/bundles')).json.data;
  assert.ok(bd.rules.length > 0 && bd.rules.every((r) => Number(r.q_value) >= Number(r.p_value) - 1e-6));
  const cand = bd.candidates[0];
  if (cand) {
    const loss = cand.ladder.find((s) => !s.profitable_at_cap);
    if (loss) {
      const bad = await call('POST', '/bundles', { tok: OWNER, body: { antecedent_product_id: cand.antecedent_product_id, consequent_product_id: cand.consequent_product_id, discount_pct: loss.discount_pct } });
      assert.equal(bad.status, 422, 'GR-06: a loss-making bundle discount is refused');
    }
    const made = await call('POST', '/bundles', { tok: OWNER, body: { antecedent_product_id: cand.antecedent_product_id, consequent_product_id: cand.consequent_product_id, discount_pct: 0 } });
    assert.ok([201, 409].includes(made.status), JSON.stringify(made.json));
    if (made.status === 201) {
      const id = made.json.data.bundle.bundle_id;
      assert.equal((await call('POST', `/bundles/${id}/decide`, { tok: STAFF, body: { decision: 'approve' } })).status, 403);
      assert.equal((await call('POST', `/bundles/${id}/decide`, { body: { decision: 'reject' } })).status, 422, 'a rejection needs a reason');
      assert.equal((await call('POST', `/bundles/${id}/decide`, { body: { decision: 'approve' } })).json.data.result.status, 'approved');
    }
  }
  assert.ok(Array.isArray(seas.seasons) && Array.isArray(seas.events));
  const dead = (await call('GET', '/inventory/dead-stock')).json.data.products;
  assert.ok(dead.every((x) => x.is_dead_stock));
});

test('assistant reports the signed-in seller’s own profit and keeps its follow-up period', async () => {
  for (const tok of [OWNER, OWNER_B]) {
    const reference = await call('GET', '/analytics/profitability?days=7', {tok});
    const result = await call('POST','/assistant/chat',{tok,key:null,body:{message:'سودم ۷ روز اخیر چقدر شد؟'}});
    assert.equal(result.status,200);
    const profit = reference.json.data.summary.current.net_profit;
    assert.ok(result.json.data.reply.includes('به ' + Number(profit).toLocaleString('fa-IR',{maximumFractionDigits:0}) + ' رسید'));
    const follow = await call('POST','/assistant/chat',{tok,key:null,body:{message:'ماه قبلش چطور؟',history:[{role:'user',text:'فروش این ماه چقدر بود؟'}]}});
    assert.deepEqual(follow.json.data.tools,['sales_report']);
    const rank = await call('POST','/assistant/chat',{tok,key:null,body:{message:'تعداد خرید',history:[{role:'user',text:'بهترین مشتری من کیه؟'}]}});
    assert.deepEqual(rank.json.data.tools,['customer_ranking']);
  }
});

test('writes need an Idempotency-Key; a cookie write from another origin is refused', async () => {
  const c = (await call('GET', '/customers?limit=1')).json.data.customers[0];
  const noKey = await call('POST', `/customers/${c.id}/consent`, { body: { channel: 'sms', granted: false }, key: null });
  assert.equal(noKey.status, 400);
  const res = await fetch(`${BASE}/customers/${c.id}/consent`, {
    method: 'POST',
    headers: { cookie: `bi_session=${OWNER}`, origin: 'https://evil.example', 'idempotency-key': randomUUID(), 'content-type': 'application/json' },
    body: JSON.stringify({ channel: 'sms', granted: false }),
  });
  assert.equal(res.status, 403);
});

test('wallet: owner credits, staff cannot; a retry replays; a reused key with another body is 422; no overspend', async () => {
  const c = (await call('GET', '/customers?limit=1')).json.data.customers[0];
  const body = { customer_id: c.id, amount: 30000, reason: 'آزمون API' };
  assert.equal((await call('POST', '/wallet/credit', { tok: STAFF, body })).status, 403);
  const key = randomUUID();
  const first = await call('POST', '/wallet/credit', { body, key });
  assert.equal(first.status, 200, JSON.stringify(first.json));
  const again = await call('POST', '/wallet/credit', { body, key });
  assert.equal(again.headers.get('idempotent-replayed'), 'true');
  assert.deepEqual(again.json, first.json);
  assert.equal((await call('POST', '/wallet/credit', { body: { ...body, amount: 99999 }, key })).status, 422);
  const bal = (await call('GET', `/wallet?customer_id=${c.id}`)).json.data.balance;
  const over = await call('POST', '/wallet/debit', { tok: STAFF, body: { customer_id: c.id, amount: bal + 1, reason: 'بیش از موجودی' } });
  assert.equal(over.status, 422);
  assert.equal(over.json.error.code, 'rule_violated');
  const spend = await call('POST', '/wallet/debit', { tok: STAFF, body: { customer_id: c.id, amount: 1000, reason: 'خرید' } });
  assert.equal(spend.status, 200);
  const tx = (await call('GET', `/wallet/transactions?customer_id=${c.id}`)).json.data.transactions;
  assert.equal(tx[0].transaction_type, 'debit');
});

test('consent and archive: withdraw a channel; archiving is one-way', async () => {
  const c = (await call('GET', '/customers?limit=200')).json.data.customers.find((x) => x.consent_sms && !x.archived_for_marketing && !x.erased);
  const w = await call('POST', `/customers/${c.id}/consent`, { tok: STAFF, body: { channel: 'sms', granted: false } });
  assert.equal(w.status, 200);
  assert.equal(w.json.data.consent.consent_sms, false);
  const g = await call('POST', `/customers/${c.id}/consent`, { tok: STAFF, body: { channel: 'sms', granted: true, evidence: 'فرم شماره ۱۲' } });
  assert.equal(g.status, 403, 'only the owner grants');
  const a = await call('POST', `/customers/${c.id}/archive-marketing`, { tok: STAFF });
  assert.equal(a.json.data.customer.archived_for_marketing, true);
  assert.equal((await call('POST', `/customers/${c.id}/consent`, { body: { channel: 'email', granted: true, evidence: 'فرم شماره ۱۲' } })).status, 404);
});

test('suggestions: only the owner decides; a rejection needs a reason; execute is the job\'s', async (t) => {
  const list = (await call('GET', '/suggestions?status=pending_approval', { tok: OWNER })).json.data.suggestions;
  const s = list[0];
  // a fresh CI database has pending suggestions from the suggestions job; a re-run may have approved them all
  if (!s) { t.skip('no pending suggestion left in this database (re-run)'); return; }
  assert.equal((await call('POST', `/suggestions/${s.id}/approve`, { tok: STAFF })).status, 403);
  assert.equal((await call('POST', `/suggestions/${s.id}/reject`, { body: {} })).status, 422);
  assert.equal((await call('POST', `/suggestions/${s.id}/execute`)).status, 409, 'not approved yet');
  const ok = await call('POST', `/suggestions/${s.id}/approve`, { body: { note: 'API' } });
  assert.equal(ok.json.data.result.status, 'approved');
  assert.equal((await call('POST', `/suggestions/${s.id}/execute`)).status, 202);
});

test('campaigns: create a draft, launch runs the gates, results are honest before measurement', async () => {
  const created = await call('POST', '/campaigns', { tok: OWNER, body: {
    name: 'API آزمون', objective: 'winback', segments: ['At Risk'], message: 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.',
  } });
  assert.equal(created.status, 201, JSON.stringify(created.json));
  const id = created.json.data.campaign.id;
  assert.equal(created.json.data.campaign.status, 'draft');
  assert.equal((await call('POST', `/campaigns/${id}/launch`, { tok: STAFF })).status, 403, 'only the owner launches');
  const launch = await call('POST', `/campaigns/${id}/launch`);
  assert.ok([200, 202].includes(launch.status), JSON.stringify(launch.json));
  const got = (await call('GET', `/campaigns/${id}`)).json.data.campaign;
  assert.ok(['approved', 'running', 'pending_approval'].includes(got.status));
  const res = (await call('GET', `/campaigns/${id}/results`)).json.data;
  assert.equal(res.measured, false);
  const bad = await call('POST', '/campaigns', { body: { name: 'x', objective: 'nope', message: 'سلام' } });
  assert.equal(bad.status, 422);
  const urgent = await call('POST', '/campaigns', { body: { name: 'فوری', objective: 'winback', segments: ['At Risk'], message: 'فقط امروز! آخرین فرصت' } });
  const ul = await call('POST', `/campaigns/${urgent.json.data.campaign.id}/launch`);
  assert.equal(ul.status, 422, 'fake urgency never passes the gate (GR-05)');
});

test('owner can open Settings and reach the subscription page', async () => {
  const opts = { headers: { cookie: `bi_session=${OWNER}` }, redirect: 'manual' };
  const settings = await fetch(new URL('/settings', BASE), opts);
  assert.equal(settings.status, 200, serverErrors);
  const html = await settings.text();
  assert.ok(html.includes('id="loyalty-title"'), 'settings form rendered: ' + serverErrors);
  assert.ok(html.includes('href="/billing"'), 'subscription link rendered');
  const review = await fetch(new URL('/service-review',BASE),opts);
  assert.equal(review.status,200,serverErrors);
  assert.ok((await review.text()).includes('اولین خروجی فروشگاه'), serverErrors);
  const billing = await fetch(new URL('/billing', BASE), opts);
  assert.equal(billing.status, 200);
  assert.ok((await billing.text()).includes('<h1>اشتراک</h1>'), 'billing page rendered');
});

async function assertPage(path, tok, marker) {
  const res = await fetch(new URL(path, BASE), { headers: {cookie: 'bi_session=' + tok}, redirect: 'manual' });
  const body = await res.text();
  assert.equal(res.status, 200, path + ' ' + serverErrors);
  assert.ok(body.replaceAll('<!-- -->','').includes(marker), path + ' missing ' + marker + ' ' + serverErrors);
  if (path === '/' && tok===OWNER) {
    const income = body.indexOf('id="revenue-progress-title"');
    assert.ok(income >= 0 && body.indexOf('id="profit-progress-title"') > income);
  }
  assert.doesNotMatch(body, /NEXT_HTTP_ERROR_FALLBACK;500|\$RX\(|<!--\$!--><template[^>]+data-dgst|id="__next_error__"/, path + ' streamed a rendering error: ' + serverErrors);
}

test('signed-in store pages finish rendering for owner and staff', async () => {
  await assertPage('/', STAFF, 'فروش و پیگیری مشتریان');
  await assertPage('/sell', STAFF, '<h1>ثبت فروش');
  await assertPage('/customers',STAFF,'مشتریان');
  for (const path of ['/goal','/report','/accounting','/settings','/assistant','/api/accounting/export']) {
    const response=await fetch(new URL(path,BASE),{headers:{cookie:'bi_session='+STAFF},redirect:'manual'});
    assert.ok([303,307,308,403].includes(response.status),path);
  }
  for(const path of ['/analytics/profitability','/analytics/uplift','/analytics/kpi','/suggestions','/models','/competitors/alerts','/bundles','/corrections']){
    assert.equal((await call('GET',path,{tok:STAFF})).status,403,path);
  }
  for(const path of ['/competitors/tracked-products','/competitors/crawler/disable','/bundles','/campaigns'])
    assert.equal((await call('POST',path,{tok:STAFF,body:{}})).status,403,path);
  for(const message of ['سودم ۷ روز اخیر چقدر شد؟','چقدر تا هدف فروش سه ماهه مانده؟']){
    const staff=await call('POST','/assistant/chat',{tok:STAFF,key:null,body:{message}});
    assert.equal(staff.status,200);
    assert.deepEqual(staff.json.data.tools,[]);
    assert.deepEqual(staff.json.data.actions,[]);
    assert.match(staff.json.data.reply,/در دسترس نیست/);
  }
  for (const tok of [OWNER]) {
    for (const [path, marker] of [['/', 'id="profit-progress-title"'], ['/goal', 'id="revenue-goal"'], ['/sell', '<h1>ثبت فروش'], ['/report', '<h1>گزارش فروشگاه'], ['/assistant', '<h1>کیمیاگر']]) {
      await assertPage(path, tok, marker);
    }
  }
});

test('today and goals remain readable while the revenue migration is pending', async () => {
  // Same disposable database as the API write tests. Restore before the next suite.
  const { client } = await import('../helpers.mjs');
  const db = client();
  await db.connect();
  try {
    await db.query('ALTER TABLE public.revenue_goals RENAME TO test_pending_revenue_goals');
    try {
      for (const path of ['/', '/goal']) await assertPage(path, OWNER, 'ثبت هدف درآمد پس از به‌روزرسانی');
    } finally {
      await db.query('ALTER TABLE public.test_pending_revenue_goals RENAME TO revenue_goals');
    }
  } finally { await db.end(); }
});

test('quick sale form renders before the per-invoice loyalty cap migration', async () => {
  const {client} = await import('../helpers.mjs');
  const db = client();
  await db.connect();
  try {
    await db.query('ALTER TABLE public.loyalty_programs RENAME COLUMN max_points_per_invoice TO test_pending_cap');
    try {
      for (const token of [OWNER, STAFF]) {
        await assertPage('/sell', token, 'class="sell-form sell-workspace"');
        if(token===OWNER)await assertPage('/settings', token, 'ویرایش قوانین باشگاه پس از به‌روزرسانی');
      }
    } finally {
      await db.query('ALTER TABLE public.loyalty_programs RENAME COLUMN test_pending_cap TO max_points_per_invoice');
    }
  } finally { await db.end(); }
});

test('home headline and progress bar follow the revenue target even with a separate profit goal', async () => {
  const {client} = await import('../helpers.mjs');
  const db = client();
  await db.connect();
  const target = 123456789;
  try {
    const {rows:[period]} = await db.query(
      "SELECT month_start, month_end, horizon_months FROM public.profit_goals WHERE seller_id=$1 AND '2026-10-01'::date BETWEEN month_start AND month_end ORDER BY updated_at DESC LIMIT 1", [A]);
    const start = period?.month_start ?? '2026-09-23';
    const end = period?.month_end ?? '2026-12-21';
    const horizon = period?.horizon_months ?? 3;
    const key = [A, horizon, start];
    const {rows:[old]} = await db.query('SELECT target,updated_at FROM public.revenue_goals WHERE seller_id=$1 AND horizon_months=$2 AND month_start=$3',key);
    await db.query('INSERT INTO public.revenue_goals(seller_id,horizon_months,month_start,month_end,target) VALUES($1,$2,$3,$4,$5) ON CONFLICT(seller_id,horizon_months,month_start) DO UPDATE SET target=excluded.target,updated_at=now()', [...key,end,target]);
    try {
      const body = await (await fetch(new URL('/', BASE), {headers:{cookie:'bi_session='+OWNER}})).text();
      const card = body.split('id="revenue-progress-title"')[1]?.split('</section>')[0] ?? '';
      const {rows:[{actual}]} = await db.query("SELECT coalesce(sum(subtotal-discount_amount),0) AS actual FROM public.v_valid_invoices WHERE seller_id=$1 AND status='completed' AND purchased_at>=app.day_start($2::date) AND purchased_at<app.day_start('2026-10-02'::date)", [A,start]);
      const percentage = (Number(actual)*100/target).toLocaleString('fa-IR',{maximumFractionDigits:1})+'٪';
      assert.ok(card.includes('<strong>'+percentage+'</strong>'), 'headline matches revenue from completed invoices');
      assert.ok(card.includes('aria-label="پیشرفت هدف درآمد فروش"'));
      assert.ok(card.includes('<h3 id="profit-progress-title">'), 'profit is visible beside revenue');
      assert.ok(card.indexOf('id="profit-progress-title"') < card.indexOf('<details'), 'no disclosure hides profit');
    } finally {
      if (old) await db.query('UPDATE public.revenue_goals SET target=$4,updated_at=$5 WHERE seller_id=$1 AND horizon_months=$2 AND month_start=$3',[...key,old.target,old.updated_at]);
      else await db.query('DELETE FROM public.revenue_goals WHERE seller_id=$1 AND horizon_months=$2 AND month_start=$3',key);
    }
  } finally { await db.end(); }
});

for (const path of [
  '/settings', '/customers', '/products', '/returns', '/basket', '/pricing', '/wholesale', '/preorders',
  '/import', '/replenishment', '/inquiries', '/acquisition', '/gifts', '/carts', '/content', '/calendar',
  '/accounting', '/tax', '/kpi', '/leaks', '/hours', '/insights', '/forecast', '/competitors', '/uplift',
  '/tourist', '/models', '/guide', '/status', '/team', '/service-review',
]) {
  test('owner navigation renders ' + path, async () => {
    await assertPage(path, OWNER, '<h1');
  });
}

test('service review provides a working report link during schema rollout', async () => {
  const {client} = await import('../helpers.mjs');
  const db = client();
  await db.connect();
  try {
    await db.query('ALTER TABLE public.service_journeys RENAME TO test_pending_journeys');
    try {
      await assertPage('/service-review', OWNER, 'گزارش همکاری پس از به‌روزرسانی');
    } finally {
      await db.query('ALTER TABLE public.test_pending_journeys RENAME TO service_journeys');
    }
  } finally { await db.end(); }
});

test('measure full signed-in dashboard, report and goal responses on the seeded store', async () => {
  for (const [path, marker] of [['/', 'id="revenue-progress-title"'], ['/goal', 'id="revenue-goal"'], ['/report', '<h1>گزارش فروشگاه']]) {
    const samples = [];
    for (let i = 0; i < 8; i++) {
      const start = performance.now();
      await assertPage(path, OWNER, marker);
      if (i > 0) samples.push(Math.round(performance.now() - start));
    }
    samples.sort((a, b) => a - b);
    console.log('PERF full response', path, 'median_ms', samples[3], 'samples_ms', samples.join(','));
  }
});

test('goal detail tabs still load when opened directly', async () => {
  for (const [tab, marker] of [['whatif','id="wi-h"'], ['team','id="team-h"'], ['history','id="hist-h"'], ['week','این هفته']]) {
    await assertPage('/goal?h=6&tab=' + tab, OWNER, marker);
  }
});

test('two signed-in stores can open their dashboards, goals and reports concurrently', async () => {
  const paths = [['/', 'id="revenue-progress-title"'], ['/goal', 'id="revenue-goal"'], ['/report', '<h1>گزارش فروشگاه']];
  const clients = [OWNER, OWNER_B].flatMap(token => paths.map(([path,marker]) => ({token,path,marker})));
  const samples = [];
  for (let wave = 0; wave < 6; wave++) {
    await Promise.all(clients.map(async ({token,path,marker}) => {
      const start = performance.now();
      await assertPage(path, token, marker);
      if (wave > 0) samples.push(Math.round(performance.now() - start));
    }));
  }
  samples.sort((a,b) => a-b);
  console.log('PERF concurrent stores=2 clients=6 samples=' + samples.length,
    'p50_ms', samples[Math.ceil(samples.length * 0.5)-1], 'p95_ms', samples[Math.ceil(samples.length * 0.95)-1]);
});

test('owner can review goal resources and nonduplicated contact sales; staff cannot enter', async () => {
  await assertPage('/goal/decisions?h=3&minutes=0&cash=0', OWNER, 'هیچ ترکیب واجد شرایطی');
  const denied = await fetch(new URL('/goal/decisions',BASE),{headers:{cookie:'bi_session='+STAFF},redirect:'manual'});
  assert.ok([303,307,308].includes(denied.status));
});

test('100 synthetic stores open their own report in ten concurrent sessions', {skip: process.env.KIMIA_SCALE_TEST!=='1'}, async () => {
  const {client} = await import('../helpers.mjs');
  const {execFileSync} = await import('node:child_process');
  const {scratchOnly,percentiles} = await import('../../scripts/load-test.mjs');
  assert.ok(scratchOnly(process.env.DATABASE_URL));
  execFileSync(process.execPath,['scripts/load-test.mjs','--stores','100','--store-mix','--months','2','--orders','10','--customers','12','--products','8','--parallel','4'],
    {env:{...process.env,LOAD_DATABASE_URL:process.env.DATABASE_URL}, timeout:180000});
  const db=client();
  await db.connect();
  let owners;
  try {
    owners=(await db.query("SELECT s.id,s.name,m.user_id FROM public.sellers s JOIN public.seller_members m ON m.seller_id=s.id AND m.role='owner' WHERE s.name LIKE 'فروشگاه آزمون بار %' ORDER BY s.name")).rows;
  } finally {await db.end();}
  assert.equal(owners.length,100);
  const times=[];
  for(let offset=0;offset<owners.length;offset+=10) {
    await Promise.all(owners.slice(offset,offset+10).map(async s=>{
      const now=Math.floor(Date.now()/1000);
      const token=signHs256({sub:s.user_id,seller_id:s.id,seller_role:'owner',role:'authenticated',aud:'authenticated',iss:'api-e2e',iat:now,exp:now+600},SECRET);
      const start=performance.now();
      await assertPage('/report',token,s.name+'</h1>');
      times.push(Math.round(performance.now()-start));
    }));
  }
  console.log('PERF scale store_reports',JSON.stringify(percentiles(times)));
});

test('assistant distinguishes observed overlap from a measured effect in the owner view', async () => {
  for (const [tok,allowed] of [[OWNER,true],[STAFF,false]]) {
    const r=await call('POST','/assistant/chat',{tok,key:null,body:{message:'سهم بازاریابی از فروش چقدر است؟'}});
    assert.equal(r.status,200);
    assert.deepEqual(r.json.data.tools,allowed ? ['contact_sales','holdout_effect'] : []);
    const portfolio = await call('POST','/assistant/chat',{tok,key:null,body:{message:'کدام اقدام برای هدف درآمد مناسب است؟'}});
    assert.equal(portfolio.status,200);
    assert.deepEqual(portfolio.json.data.tools,allowed ? ['goal_portfolio'] : []);
  }
});

test('assistant uses the requested goal period for decisions, observed sales and follow-ups', async () => {
  const first = 'کدام اقدام برای هدف درآمد سه ماهه مناسب است؟';
  for (const [message,history,tool,horizon,label] of [
    [first,[],'goal_portfolio',3,'۳ ماهه'],
    ['برای شش ماهه چی؟',[{role:'user',text:first}],'goal_portfolio',6,'۶ ماهه'],
    ['سهم بازاریابی از فروش دوره یک‌ساله چقدر است؟',[],'contact_sales',12,'یک ساله'],
  ]) {
    const r = await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message,history}});
    assert.equal(r.status,200);
    assert.ok(r.json.data.tools.includes(tool));
    assert.ok(r.json.data.reply.includes(label));
    assert.equal(r.json.data.actions[0].href,'/goal/decisions?h='+horizon);
  }
  const invalid = await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message:'کدام اقدام برای هدف دو ماهه مناسب است؟'}});
  assert.equal(invalid.status,200);
  assert.deepEqual(invalid.json.data.tools,[]);
  assert.equal(invalid.json.data.actions[0].href,'/goal');
});

test('assistant decision link reproduces the merchant resource limits and a zero-minute plan', async () => {
  const message = 'کدام اقدام برای هدف شش ماهه با ۰ دقیقه وقت، بودجه ۳۰۰ هزار تومان و حداقل حاشیه سود ۱۵ درصد مناسب است؟';
  const r = await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message}});
  assert.equal(r.status,200);
  assert.deepEqual(r.json.data.tools,['goal_portfolio']);
  const href = r.json.data.actions[0].href;
  assert.equal(new URL(href,BASE).pathname,'/goal/decisions');
  assert.deepEqual(Object.fromEntries(new URL(href,BASE).searchParams),{h:'6',cash:'300000',minutes:'0',margin:'15'});
  assert.match(r.json.data.reply,/ترکیب واجد شرایطی پیدا نشد/);
  await assertPage(href,OWNER,'هیچ ترکیب واجد شرایطی');
  const unclear = await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message:'کدام اقدام با ۱۰ تا ۲۰ دقیقه وقت مناسب است؟'}});
  assert.deepEqual(unclear.json.data.tools,[]);
  assert.deepEqual(unclear.json.data.actions,[]);
});

test('a follow-up changes the selected resource while keeping other limits in the signed-in decision page', async () => {
  const history = [
    {role:'user',text:'کدام اقدام برای هدف شش ماهه با ۲۰ دقیقه وقت، بودجه ۳۰۰ هزار تومان و حداقل حاشیه سود ۱۵ درصد مناسب است؟'},
    {role:'user',text:'حالا بودجه ۱ میلیون تومان چی؟'},
  ];
  const r = await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message:'فقط ۰ دقیقه وقت دارم',history}});
  assert.equal(r.status,200);
  assert.deepEqual(r.json.data.tools,['goal_portfolio']);
  const href = r.json.data.actions[0].href;
  assert.deepEqual(Object.fromEntries(new URL(href,BASE).searchParams),{h:'6',cash:'1000000',minutes:'0',margin:'15'});
  await assertPage(href,OWNER,'هیچ ترکیب واجد شرایطی');
});

test('owner can evaluate purchase cash on the goal decision page separately from marketing cash', async () => {
  await assertPage('/goal/decisions?h=3&purchase=۱۰۰۰۰۰۰&cash=0',OWNER,'هر گزینه یک سفارش جداگانه است');
  await assertPage('/goal/decisions?h=3&purchase=0',OWNER,'برای مقایسه سفارش بعدی');
});

test('assistant uses the same purchase budget and horizon as the signed-in restock page', async () => {
  const ask = (tok,message) => call('POST','/assistant/chat',{tok,key:null,body:{message}});
  const message = 'برای هدف شش ماهه با ۲٫۵ میلیون تومان چه کالایی بخرم؟';
  const owner = await ask(OWNER,message);
  assert.equal(owner.status,200);
  assert.deepEqual(owner.json.data.tools,['goal_restock']);
  const href = owner.json.data.actions[0].href;
  assert.equal(href,'/goal/decisions?h=6&purchase=2500000#purchase-goal');
  await assertPage(href,OWNER,'هر گزینه یک سفارش جداگانه است');
  const zero = await ask(OWNER,'با بودجه خرید کالا ۰ تومان چی بخرم؟');
  assert.match(zero.json.data.reply,/بودجه خرید صفر است/);
  const unclear = await ask(OWNER,'با این بودجه چه کالاهایی بخرم؟');
  assert.deepEqual(unclear.json.data.actions,[]);
  assert.match(unclear.json.data.reply,/عدد و واحد پول/);
  const staff = await ask(STAFF,message);
  assert.deepEqual(staff.json.data.tools,[]);
  assert.deepEqual(staff.json.data.actions,[]);
});

test('merchant can ask about incremental profit directly and find the same evidence on the decision page', async()=>{
  const result=await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message:'بازاریابی چقدر سود اضافه ایجاد کرد؟'}});
  assert.equal(result.status,200);
  assert.deepEqual(result.json.data.tools,['contact_sales','holdout_effect']);
  const evidence=result.json.data.reply.match(/گروه مقایسه بازاریابی فعال نیست|از شروع مقایسه|برای سنجش اثر، هر گروه|در بازه بررسی \(حداکثر ۳۰ روز\)/);
  assert.ok(evidence,'assistant must explain the state of marketing evidence');
  await assertPage(result.json.data.actions[0].href,OWNER,evidence[0]);
});

test('marketing repeat question opens the scoreboard for owners and protects the staff chat', async()=>{
  for (const [tok,allowed] of [[OWNER,true],[STAFF,false]]) {
    const result=await call('POST','/assistant/chat',{tok,key:null,body:{message:'کدام نوع کمپین را تکرار کنم؟'}});
    assert.equal(result.status,200);
    assert.deepEqual(result.json.data.tools,allowed ? ['action_scoreboard'] : []);
    if (allowed) {
      assert.match(result.json.data.reply,/۳۶۵ روز اخیر/);
      assert.equal(result.json.data.actions[0].href,'/uplift?view=score#score-h');
      await assertPage(result.json.data.actions[0].href,OWNER,'کارنامه سود هر نوع اقدام');
    } else assert.deepEqual(result.json.data.actions,[]);
  }
});

test('limited-budget campaign question opens the historical cost comparison', async()=>{
  const result=await call('POST','/assistant/chat',{tok:OWNER,key:null,body:{message:'با بودجه محدود کدام نوع کمپین را تکرار کنم؟'}});
  assert.equal(result.status,200);
  assert.deepEqual(result.json.data.tools,['campaign_cost_efficiency']);
  assert.match(result.json.data.reply,/۳۶۵ روز اخیر/);
  await assertPage(result.json.data.actions[0].href,OWNER,'مقایسه بازده هزینه کمپین‌ها');
});

test('one store moves from its revenue gap through approval, execution, a sale and a return to a revised decision', async()=>{
  const {client}=await import('../helpers.mjs');
  const db=client();
  await db.connect();
  const seller=randomUUID(), owner=randomUUID(), customer=randomUUID();
  const claims={seller_id:seller,sub:owner,seller_role:'owner',role:'authenticated'};
  const now=Math.floor(Date.now()/1000);
  const tok=signHs256({...claims,aud:'authenticated',iss:'api-e2e',iat:now,exp:now+600},SECRET);
  const q=async(sql,args)=>(await db.query(sql,args)).rows[0];
  const ask=async(message)=>{
    const res=await call('POST','/assistant/chat',{tok,key:null,body:{message}});
    assert.equal(res.status,200,JSON.stringify(res.json));
    return res.json.data;
  };
  const importInvoice=async(order,day,amount,status='completed')=>{
    const record={order_number:order,customer_code:'REF',status,purchased_at:day+'T12:00:00Z',
      items:[{sku:'REF',quantity:1,unit_price:amount,unit_cost:1000000}]};
    const {r}=await q("SELECT public.import_batch('invoices',$1,$2::jsonb) AS r",[randomUUID(),JSON.stringify([record])]);
    assert.equal(r.rejected,0,JSON.stringify(r));
  };
  const check=async(actual,remaining,gap,choice)=>{
    const money=n=>n.toLocaleString('fa-IR')+' میلیون تومان';
    const progress=await ask('چقدر تا هدف درآمد سه ماهه مانده؟');
    assert.ok(progress.reply.includes(money(actual)),progress.reply);
    assert.ok(progress.reply.includes(money(remaining)+' تا هدف مانده'),progress.reply);
    await assertPage('/',tok,'مانده تا هدف درآمد</dt><dd>'+money(remaining));
    await assertPage('/basket',tok,'مانده درآمد '+money(remaining));
    const plan=await ask('کدام اقدام برای هدف سه ماهه با ۲ دقیقه وقت و بودجه ۲ میلیون تومان مناسب است؟');
    assert.deepEqual(plan.tools,['goal_portfolio']);
    assert.ok(plan.reply.includes(choice),plan.reply);
    await assertPage(plan.actions[0].href,tok,'کسری پایان دوره '+money(gap));
    await assertPage(plan.actions[0].href,tok,choice);
  };
  try {
    await db.query("INSERT INTO public.sellers(id,name) VALUES($1,'فروشگاه سناریوی مرجع')",[seller]);
    await db.query("INSERT INTO public.seller_members(seller_id,user_id,role,status,is_default) VALUES($1,$2,'owner','active',true)",[seller,owner]);
    await db.query("INSERT INTO public.customers(id,seller_id,code,phone,marketing_consent,consent_sms,created_at) VALUES($1,$2,'REF','09129994455',true,true,'2026-07-01')",[customer,seller]);
    await db.query("INSERT INTO public.products(seller_id,sku,name,cost_price,sale_price) VALUES($1,'REF','کالای مرجع',1000000,50000000)",[seller]);
    await db.query("INSERT INTO public.revenue_goals(seller_id,horizon_months,month_start,month_end,target) VALUES($1,3,'2026-07-23','2026-10-21',500000000)",[seller]);
    await db.query("INSERT INTO public.messaging_settings(seller_id,messaging_enabled) VALUES($1,true) ON CONFLICT(seller_id) DO UPDATE SET messaging_enabled=true",[seller]);
    const options=[['پیگیری اول',80000000,12000000],['پیگیری دوم',75000000,10000000],['فروش سودآور',40000000,18000000]];
    const ids=[];
    for(const [title,revenue,profit] of options){
      const {id}=await q(`INSERT INTO public.smart_suggestions(seller_id,customer_id,engine,suggestion_type,title,description,reason_code,
        reason_metadata_json,confidence_score,expected_revenue,expected_cost,expected_net_profit,risk_level,recommended_channel,
        recommended_tone,recommended_incentive,status,idempotency_key,expires_at)
        VALUES($1,$2,'customer',$7,$3,'آزمون','test','{}',1,$4,1000,$5,'low','sms','welcoming','none','pending_approval',$6,now()+interval '1 day') RETURNING id`,
        [seller,customer,title,revenue,profit,randomUUID(),title===options[1][0]?'cross_sell':'welcome']);
      ids.push(id);
    }
    await db.query("SELECT set_config('request.jwt.claims',$1,false)",[JSON.stringify(claims)]);
    await db.query('SET ROLE authenticated');
    await importInvoice('baseline','2026-08-15',161000000);
    await importInvoice('preceding','2026-09-20',70000000);
    await importInvoice('recent','2026-09-28',49000000);
    await db.query('RESET ROLE');
    await db.query("UPDATE public.messaging_settings SET messaging_enabled=false WHERE seller_id=$1",[seller]);
    const paused=await ask('کدام اقدام برای هدف سه ماهه مناسب است؟');
    assert.match(paused.reply,/ارسال پیام بازاریابی برای فروشگاه خاموش است/);
    await assertPage('/goal/decisions?h=3',tok,'ارسال پیام بازاریابی برای فروشگاه خاموش است');
    await db.query("UPDATE public.messaging_settings SET messaging_enabled=true WHERE seller_id=$1",[seller]);
    await db.query('SET ROLE authenticated');
    await check(280,220,80,options[0][0]);
    await assertPage('/goal/decisions?h=3&source=basket',tok,options[1][0]);
    await assertPage('/goal/decisions?h=3&source=basket',tok,'بیشترین پوشش برآوردی در میان ترکیب‌های بررسی‌شده ۷۵ میلیون تومان');
    await assertPage('/goal/decisions?h=3&source=replenishment',tok,'هیچ ترکیب واجد شرایطی');
    await assertPage('/assistant?h=3',tok,'کدام اقدام برای هدف ۳ ماهه مناسب است؟');
    await assertPage('/goal/decisions?h=3&minutes=2&shared=1000&purchase=10000',tok,'بودجه قابل استفاده برای سفارش ۰ تومان');
    const {id:product}=await q("SELECT id FROM public.products WHERE sku='REF'");
    const {r:tracking}=await q("SELECT public.track_competitor_product($1,'رقیب مرجع','manual',NULL,NULL) AS r",[product]);
    await db.query("SELECT public.record_competitor_price($1,20000000,'in_stock','2026-10-01T10:00:00Z','manual',$2)",[tracking.tracking_id,randomUUID()]);
    await assertPage('/competitors?h=3&margin=10',tok,'با قیمت رقیب مرجع، ۴ واحد لازم است');
    await assertPage('/competitors?h=3&margin=99',tok,'هم‌قیمت شدن با رقیب را توجیه نمی‌کند');
    const blocked=await call('POST','/suggestions/'+ids[0]+'/approve',{tok,body:{note:'پیش از بررسی'}});
    assert.ok(blocked.status>=400 && blocked.status<500,JSON.stringify(blocked.json));
    await db.query('RESET ROLE');
    const {sub}=await q("select app.operator_support_member($1,'+989129994452') sub",[seller]);
    await db.query('SET ROLE authenticated');
    await q('select public.team_set_support_data($1,true)',[sub]);
    const review=async(kind,id)=>{
      await q("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({...claims,sub,seller_role:'support'})]);
      await q(`insert into public.coach_reviews(kind,id,body) select $1,id,jsonb_build_object('terms',app.review_terms(to_jsonb(c))) from public.${kind} c where id=$2`,[kind,id]);
      assert.equal((await q("update public.coach_reviews set state='ready' where id=$1 returning reviewer",[id])).reviewer,sub);
      await q("select set_config('request.jwt.claims',$1,false)",[JSON.stringify(claims)]);
    };
    await review('smart_suggestions',ids[0]);
    const approved=await call('POST','/suggestions/'+ids[0]+'/approve',{tok,body:{note:'سناریوی مرجع'}});
    assert.equal(approved.json.data.result.status,'approved');
    await db.query('RESET ROLE');
    await db.query('SET ROLE app_worker');
    const run=()=>q("SELECT public.execute_suggestions('2026-10-01','2026-10-01T07:00:00Z') AS r");
    assert.equal((await run()).r.campaigns_created,1);
    await db.query('RESET ROLE');
    await db.query('SET ROLE authenticated');
    const {campaign_id:cid}=await q("select campaign_id from public.smart_suggestions where id=$1 and status='scheduled'",[ids[0]]);
    assert.equal((await q('select status from public.campaigns where id=$1',[cid])).status,'pending_approval');
    await review('campaigns',cid);
    assert.equal((await q("select public.decide_campaign($1,true,'مجوز مالک') r",[cid])).r.status,'approved');
    await db.query('RESET ROLE');
    await db.query('SET ROLE app_worker');
    assert.equal((await run()).r.campaigns_created,0);
    await db.query('RESET ROLE');
    assert.equal((await q('SELECT status FROM public.smart_suggestions WHERE id=$1',[ids[0]])).status,'executed');
    for(const outcome of ['messaged','reached']) await db.query(`INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key)
      VALUES($1,$2,$3,'2026-10-01T09:00:00Z',$4)`,[seller,customer,outcome,randomUUID()]);
    await db.query('SET ROLE authenticated');
    await check(280,220,80,options[1][0]);
    await assertPage('/goal/decisions?h=3',tok,'هنوز قابل گزارش نیست');
    await importInvoice('outcome','2026-10-01',50000000);
    await check(330,170,30,options[2][0]);
    const contacts=await ask('فروش پس از تماس برای هدف سه ماهه چقدر است؟');
    assert.match(contacts.reply,/۵۰ میلیون تومان چند تماس پیش از خرید/);
    await importInvoice('outcome','2026-10-01',50000000,'refunded');
    await check(280,220,80,options[1][0]);
    const returns=await ask('مرجوعی پس از تماس برای هدف سه ماهه چقدر است؟');
    assert.match(returns.reply,/۱ فاکتور اکنون مرجوع شده است/);
    assert.match(returns.reply,/ارزش کالای مرجوعی ۵۰ میلیون تومان/);
    const {campaign_id}=await q('SELECT campaign_id FROM public.smart_suggestions WHERE id=$1',[ids[0]]);
    await db.query('RESET ROLE');
    await db.query('SET ROLE app_worker');
    await db.query("SELECT app.measure_campaign_at($1,'2026-10-09')",[campaign_id]);
    await assertPage('/goal/decisions?h=3',tok,'نمونه ناکافی');
    await assertPage('/goal/decisions?h=3',tok,'پیش از افزایش بودجه، اندازه گروه مقایسه را بازبینی کنید');
  } finally {await db.end();}
});

test('reference books reconcile the revenue goal, cash collection and merchandise profit after a return', async () => {
  const {client} = await import('../helpers.mjs');
  const db = client();
  const seller = randomUUID(), owner = randomUUID(), customer = randomUUID();
  const claims = {seller_id:seller,sub:owner,seller_role:'owner',role:'authenticated'};
  const tok = signHs256({...claims,aud:'authenticated',iss:'api-e2e',exp:Math.floor(Date.now()/1000)+600},SECRET);
  const day = '2026-10-01';
  const one = async (sql,args) => (await db.query(sql,args)).rows[0];
  await db.connect();
  try {
    await db.query("INSERT INTO public.sellers(id,name) VALUES($1,'دفتر مرجع')",[seller]);
    await db.query("INSERT INTO public.seller_members(seller_id,user_id,role,status,is_default) VALUES($1,$2,'owner','active',true)",[seller,owner]);
    await db.query("INSERT INTO public.customers(id,seller_id,code) VALUES($1,$2,'LEDGER')",[customer,seller]);
    const product = await one("INSERT INTO public.products(seller_id,sku,name,cost_price,sale_price) VALUES($1,'L1','کالا',1000000,3000000) RETURNING id",[seller]);
    await db.query("INSERT INTO public.revenue_goals(seller_id,horizon_months,month_start,month_end,target) VALUES($1,3,'2026-07-23','2026-10-21',10000000)",[seller]);
    await db.query("SELECT set_config('request.jwt.claims',$1,false)",[JSON.stringify(claims)]);
    await db.query('SET ROLE authenticated');
    await db.query('SELECT public.acc_init()');
    const cash = await one("SELECT id FROM public.acc_accounts WHERE kind='cash' AND is_system");
    const sale = async (parts) => (await one('SELECT public.acc_sale($1) AS r',[{customer_id:customer,date:day,idempotency_key:randomUUID(),...parts}])).r;
    const invoice = await sale({items:[{product_id:product.id,quantity:2,unit_price:3000000,discount_amount:400000}],
      discount_amount:100000,tax:500000,shipping:200000,payments:[{account_id:cash.id,amount:4000000}]});
    assert.deepEqual([invoice.total,invoice.due],[6200000,2200000]);
    await db.query('SELECT public.acc_money($1)',[{kind:'receipt',customer_id:customer,account_id:cash.id,amount:2000000,date:day,idempotency_key:randomUUID()}]);
    const returned = await sale({items:[{product_id:product.id,quantity:1,unit_price:2000000}],payments:[{account_id:cash.id,amount:2000000}]});
    await assertPage('/goal?h=3',tok,'<strong>۷٫۵ میلیون تومان</strong>');
    await db.query("SELECT public.acc_void_sale($1,'returned','مرجوعی مرجع',$2)",[returned.invoice_id,day]);
    const journal = await db.query(`SELECT a.kind,sum(l.debit-l.credit)::float8 AS balance
      FROM public.acc_entries e JOIN public.acc_lines l ON l.entry_id=e.id JOIN public.acc_accounts a ON a.id=l.account_id
      WHERE e.entry_date=$1 AND e.kind IN ('sale','receipt','reversal') GROUP BY a.kind`,[day]);
    const balances=Object.fromEntries(journal.rows.map(row=>[row.kind,row.balance]));
    for (const [kind,value] of Object.entries({cash:6000000,receivable:200000,sales:-5500000,
      shipping_income:-200000,tax_payable:-500000,cogs:2000000,inventory:-2000000})) assert.equal(balances[kind],value,kind);
    const books=await one('SELECT public.acc_profit_loss($1,$1) AS r',[day]);
    assert.equal(books.r.net_profit,3700000);
    await assertPage('/goal?h=3',tok,'فروش ثبت‌شده <strong>۵٫۵ میلیون تومان</strong>');
    await assertPage('/goal?h=3',tok,'سود ثبت‌شده <strong>۳٫۵ میلیون تومان</strong>');
    await assertPage('/goal?h=3',tok,'کارت‌خوان) · ۶ میلیون تومان');
    const first='چقدر تا هدف درآمد سه ماهه مانده؟';
    const ask=async body=>(await call('POST','/assistant/chat',{tok,key:null,body})).json.data;
    const answer=await ask({message:first});
    assert.match(answer.reply,/۴٫۵ میلیون تومان تا هدف مانده/);
    const request='کدام اقدام برای هدف سه ماهه با بودجه ۳۰۰ هزار تومان مناسب است؟';
    const plan=await ask({message:request});
    const follow=await ask({message:'فقط ۰ دقیقه وقت دارم',history:[{role:'user',text:request},{role:'assistant',text:plan.reply}]});
    assert.equal(new URL(follow.actions[0].href,BASE).searchParams.get('cash'),'300000');
    assert.equal(new URL(follow.actions[0].href,BASE).searchParams.get('h'),'3');
    assert.deepEqual(follow.tools,['goal_portfolio']);
    assert.equal(new URL(follow.actions[0].href,BASE).searchParams.get('minutes'),'0');
  } finally { await db.end(); }
});

test('desktop menu keeps seller workflows under their intelligence areas', async () => {
  const page = await fetch(new URL('/customers/groups', BASE), {headers:{cookie:'bi_session='+OWNER}});
  assert.equal(page.status, 200);
  const html = await page.text();
  const nav = html.match(/<aside class="sidebar">([\s\S]*?)<\/aside>/)?.[1];
  assert.ok(nav);
  for (const [group, href] of [
    ['هوش مشتری','/customers/groups'],['هوش فروش','/inquiries'],['هوش کالا و موجودی','/products'],
    ['هوش بازاریابی','/report#campaigns-h'],['هوش مالی','/leaks'],['پرونده رشد','/decisions'],['حسابداری','/accounting'],
  ]) {
    const section = nav.split('<summary class="nav-title">'+group+'</summary>')[1]?.split('<summary class="nav-title">')[0];
    assert.ok(section?.includes('href="'+href+'"'),group);
  }
  const settings = await fetch(new URL('/settings', BASE), {headers:{cookie:'bi_session='+OWNER}});
  assert.equal(settings.status, 200);
  const tools = (await settings.text()).split('<summary>ابزارهای اختیاری و وضعیت سامانه</summary>')[1]?.split('</details>')[0];
  assert.ok(tools);
  for (const [group, href] of [['هوش کالا و موجودی','/basket'],['هوش بازار و رقبا','/competitors']]) {
    const section = nav.split('<summary class="nav-title">'+group+'</summary>')[1]?.split('<summary class="nav-title">')[0];
    const link = 'href="'+href+'"';
    assert.equal(Number(!!section?.includes(link)) + Number(tools.includes(link)), 1, href);
  }
  assert.ok(nav.indexOf('href="/sell"') < nav.indexOf('class="nav-title"'));
  const current = nav.match(/<a [^>]*aria-current="page"[^>]*>/g);
  assert.equal(current?.length, 1);
  assert.match(current[0], /href="\/customers\/groups"/);
});

async function withRegisterBrowser(run, desktop=false) {
  const port=PORT+21000, host='http://127.0.0.1:'+port, origin=new URL(BASE).origin;
  const driver=spawn('chromedriver',['--port='+port],{stdio:'ignore'});
  let launchError, session;
  driver.once('error',e=>{launchError=e;});
  const wd=async (path,body) => {
    const res=await fetch(host+path,{method:body===undefined?'GET':'POST',headers:{'content-type':'application/json'},body:JSON.stringify(body)});
    const {value}=await res.json();
    assert.ok(res.ok,value?.message ?? path);
    return value;
  };
  try {
    for(let i=0;i<50;i++){
      if(launchError) throw launchError;
      try { await wd('/status'); break; } catch { await new Promise(r=>setTimeout(r,100)); }
    }
    const result=await wd('/session',{capabilities:{alwaysMatch:{browserName:'chrome','goog:chromeOptions':{
      args:['--headless=new','--disable-dev-shm-usage','--no-sandbox', '--window-size=1366,768'],
      ...(desktop ? {} : {mobileEmulation:{deviceMetrics:{width:390,height:844,pixelRatio:2,mobile:true,touch:true}}})
    }}}});
    session='/session/'+result.sessionId;
    const command=(name,body)=>wd(session+name,body);
    const script=(script,args=[])=>command('/execute/sync',{script,args});
    await command('/url',{url:origin+'/login'});
    await command('/cookie',{cookie:{name:'bi_session',value:OWNER,path:'/'}});
    await run({command,script,origin});
  } finally {
    try { if(session) await fetch(host+session,{method:'DELETE'}); } finally { driver.kill(); }
  }
}


test('phone viewport and throttled network: Today, sale and assistant round trip',{skip:!process.env.KIMIA_SCALE_TEST},()=>withRegisterBrowser(async({command,script,origin})=>{
    await command('/goog/cdp/execute',{cmd:'Network.emulateNetworkConditions',params:{offline:false,latency:100,downloadThroughput:200000,uploadThroughput:95000}});
    for(const [path,selector] of [['/','#revenue-progress-title'],['/sell','.sell-form'],['/assistant','#assistant-q']]){
      await command('/url',{url:origin+path});
      // The goal card streams separately. Chrome can fire load with the card
      // still in React's hidden staging container. Require the visible card.
      if(path==='/'){
        const deadline=performance.now()+2000;
        while(performance.now()<deadline && !await script("return !!document.querySelector(arguments[0])?.getClientRects().length",[selector])){
          await new Promise(resolve=>setTimeout(resolve,50));
        }
      }
      const stats=await script("return {visible:!!document.querySelector(arguments[0])?.getClientRects().length,width:innerWidth,ms:Math.round(performance.getEntriesByType('navigation')[0].loadEventEnd)}",[selector]);
      assert.equal(stats.visible,true,path);
      assert.equal(stats.width,390,path);
      assert.ok(await script(`
        const nav = document.querySelector('.tabbar');
        return document.documentElement.scrollWidth <= innerWidth
          && nav.getBoundingClientRect().bottom <= innerHeight + 1
          && [...nav.children].every(tab => {
            const {width, height} = tab.getBoundingClientRect();
            return width >= 44 && height >= 44;
          });
      `), path + ' fits the phone and has usable touch targets');
      console.log('PHONE navigation',path,stats.ms,'ms');
      if(path==='/'){
        assert.equal(await script("return document.querySelectorAll('#drawer a').length"),0);
        await script("document.querySelector('.appbar-menu').click()");
        for (let n=0;n<40 && !await script("return !!document.querySelector('#drawer:modal')");n++) await new Promise(r=>setTimeout(r,50));
        assert.ok(await script("return document.querySelector('#drawer:modal')?.contains(document.activeElement)"));
        for(const [group, href] of [['هوش مشتری','/customers'],['هوش کالا و موجودی','/basket'],['هوش بازاریابی','/report#campaigns-h']]){
          assert.ok(await script("return [...document.querySelectorAll('#drawer .nav-tools')].some(d=>d.querySelector('summary').textContent===arguments[0] && [...d.querySelectorAll('a')].some(a=>a.getAttribute('href')===arguments[1]))",[group,href]));
        }
        assert.deepEqual(await script("return [...document.querySelectorAll('.tabbar a')].map(a=>a.getAttribute('href')).slice(0,3)"),['/','/sell','/customers']);
        await script("document.querySelector('#drawer button').click()");
        assert.equal(await script("return !!document.querySelector('#drawer:modal')"),false);
      }
      if(path==='/sell'){
        assert.ok(await script("return document.documentElement.scrollWidth <= innerWidth && document.querySelector('.sell-checkout').getBoundingClientRect().top >= document.querySelector('.sell-cart').getBoundingClientRect().bottom"), 'mobile sale fits and stacks');
        const productName = await script("return document.querySelector('.sell-form select[required]').options[1].text");
        const search = await command('/element',{using:'css selector',value:'.sell-code input'});
        await command('/element/'+search['element-6066-11e4-a52e-4f735466cecf']+'/value',{text:productName});
        const found = await command('/element',{using:'css selector',value:'.sell-matches button'});
        await command('/element/'+found['element-6066-11e4-a52e-4f735466cecf']+'/click',{});
        assert.equal(await script("return document.querySelector('.sell-form select[required]').selectedOptions[0].text"),productName);
        const start=performance.now();
        const submit=await command('/element',{using:'css selector',value:'.sell-submit:not([disabled])'});
        await command('/element/'+submit['element-6066-11e4-a52e-4f735466cecf']+'/click',{});
        let receipt;
        for(let i=0;i<100&&!receipt;i++){
          receipt=await script("return document.body.innerText.match(/فروش S-\\d+ ثبت شد/)?.[0] || ''");
          if(!receipt) await new Promise(r=>setTimeout(r,100));
        }
        assert.ok(receipt,'mobile sale confirmation: '+await script("return location.pathname+' '+([...document.querySelectorAll('[role=alert],.notice')].map(e=>e.textContent).join(' '))"));
        console.log('PHONE sale confirmation',Math.round(performance.now()-start),'ms');
      }
    }
    const field=await command('/element',{using:'css selector',value:'#assistant-q'});
    const element='/element/'+field['element-6066-11e4-a52e-4f735466cecf'];
    await command(element+'/value',{text:'چقدر تا هدف درآمد سه ماهه مانده؟'});
    const start=performance.now();
    const button=await command('/element',{using:'css selector',value:'.assistant form button[type=submit]'});
    await command('/element/'+button['element-6066-11e4-a52e-4f735466cecf']+'/click',{});
    let reply='';
    for(let i=0;i<100&&!reply;i++){
      reply=await script("return document.querySelector('.assistant-turns li.assistant:not(.muted)')?.textContent || ''");
      if(!reply) await new Promise(r=>setTimeout(r,100));
    }
    assert.match(reply,/هدف|درآمد/);
    console.log('PHONE assistant reply',Math.round(performance.now()-start),'ms');
}));

for (const desktop of [false,true]) test((desktop?'desktop':'mobile')+' POS retains the encrypted sale after reload and transfers when reconnected',{skip:!process.env.KIMIA_SCALE_TEST},()=>withRegisterBrowser(async({command,script,origin})=>{
    const {client,ownerOf}=await import('../helpers.mjs');
    const conn=client();await conn.connect();
    let device;
    try {
      await conn.query('BEGIN');
      await conn.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(ownerOf(A))]);
      const br=(await conn.query('SELECT public.pos_add_branch($1) b',['offline-'+randomUUID()])).rows[0].b;
      device=(await conn.query("SELECT public.pos_bind_device($1,'browser') d",[br])).rows[0].d;
      await conn.query('COMMIT');
    } finally {await conn.end();}
    await command('/cookie',{cookie:{name:'kimia_pos',value:device,path:'/pos'}});
    await command('/url',{url:origin+'/pos'});
    assert.ok(await script("return !!document.querySelector('.sell-cart') && document.documentElement.scrollWidth <= innerWidth"), 'register fits viewport');
    if (desktop) assert.ok(await script("return document.querySelector('.sell-checkout').getBoundingClientRect().right <= document.querySelector('.sell-cart').getBoundingClientRect().left"), 'wide register places checkout beside cart');
    await command('/url',{url:origin+'/pos-local/register.html'});
    const until=async condition=>{
      for(let n=0;n<100;n++){if(await script('return '+condition))return;await new Promise(r=>setTimeout(r,100));}
      assert.fail(condition+' '+await script("return document.querySelector('#status')?.innerText"));
    };
    const unlock=async()=>{
      await until("document.getElementById('unlock')?.hidden===false");
      await script("document.querySelector('#pin').value='fixture-only';document.querySelector('#unlock').requestSubmit()");
      await until("document.querySelector('#counter')?.hidden===false");
    };
    await unlock();
    assert.ok(await script("return document.documentElement.scrollWidth <= innerWidth"), 'offline register fits viewport');
    if (desktop) {
      assert.ok(await script("return innerWidth>=900 && document.documentElement.scrollWidth<=innerWidth"));
      assert.ok(await script("const sale=document.querySelector('#sale').getBoundingClientRect(), transfer=document.querySelector('.transfer').getBoundingClientRect();return transfer.right<=sale.left"));
      const input=await command('/element',{using:'css selector',value:'#query'});
      await command('/element/'+input['element-6066-11e4-a52e-4f735466cecf']+'/value',{text:'آزمون'});
      assert.equal(await script("return document.activeElement.id"),'query');
    }
    await until("navigator.serviceWorker.controller!==null");
    await command('/goog/cdp/execute',{cmd:'Network.emulateNetworkConditions',params:{offline:true,latency:0,downloadThroughput:0,uploadThroughput:0}});
    await script(`document.querySelector('#name').value='مشتری صندوق همراه';document.querySelector('#phone').value='09129997654';
      const product=document.querySelector('#items select');product.selectedIndex=1;product.dispatchEvent(new Event('change'));
      document.querySelector('#items .price').value='1000';document.querySelector('#sale').requestSubmit();`);
    await until("document.querySelectorAll('#pending li').length===1");
    await command('/refresh',{});
    await unlock();
    await until("document.querySelectorAll('#pending li').length===1");
    await command('/goog/cdp/execute',{cmd:'Network.emulateNetworkConditions',params:{offline:false,latency:10,downloadThroughput:200000,uploadThroughput:95000}});
    await script("document.querySelector('#sync').click()");
    await until("document.querySelector('#status').textContent.includes('منتقل شد') && !document.querySelector('#pending li')");

},desktop));

test('owner constraints reach coaching on the first turn, with no automatic call or SMS', async()=>{
  for(const [message,marker] of [
    ['امروز ۲۰ دقیقه وقت دارم ولی نمی‌خوام به مشتری زنگ بزنم','بدون تماس'],
    ['امروز ۱۵ دقیقه وقت دارم اما فقط پیامک بفرست','فقط پیامک'],
    ['امروز تا ساعت ۳ وقت دارم','تهران'],
    ['۳۰ دقیقه وقت داشتم ولی الان اصلاً وقت ندارم','الان چند دقیقه']
  ]){
    const r=await call('POST','/assistant/chat',{tok:OWNER,body:{message},key:null});
    assert.equal(r.status,200);assert.deepEqual(r.json.data.tools,['growth']);
    assert.ok(r.json.data.reply.includes(marker),r.json.data.reply);
    assert.ok(r.json.data.actions.every(x=>x.href.startsWith('/growth')));
  }
});

test('explicit owner goal keeps the growth page on the selected period after secondary edits',async()=>{
 const {client}=await import('../helpers.mjs');
 const db=client();
 await db.connect();
 let version;
 const created=[];
 try{
   for(const h of [3,12]){
     const result=await db.query("insert into public.revenue_goals(seller_id,horizon_months,month_start,month_end,target) values($1,$2,'2026-10-01','2026-10-01'::date+($2*29),88000000) on conflict do nothing",[A,h]);
     if(result.rowCount)created.push(h);
   }
   version=(await db.query("insert into app.goal_choices(seller,actor,horizon,starts,ends) values($1,$2,3,'2026-10-01','2026-12-27') returning version",[A,seedUuid('user:negarin:owner')])).rows[0].version;
   if(created.includes(12))await db.query("update public.revenue_goals set updated_at=clock_timestamp(),target=90000000 where seller_id=$1 and horizon_months=12 and month_start='2026-10-01'",[A]);
   await assertPage('/goal',OWNER,'همین دوره مبنای کوچینگ است');
   await assertPage('/growth',OWNER,'انتخاب مالک، نسخه '+version);
   await assertPage('/goal?h=12',OWNER,'به عنوان هدف اصلی');
 }finally{
   if(version)await db.query('delete from app.goal_choices where version=$1',[version]);
   await db.query("delete from public.revenue_goals where seller_id=$1 and horizon_months=any($2::int[]) and month_start='2026-10-01'",[A,created]);
   await db.end();
 }
});

test('approved handoff reaches support, lead and manager screens, then disappears on withdrawal',async()=>{
 const {client}=await import('../helpers.mjs');
 const db=client();
 await db.connect();
 const admin=randomUUID(),lead=randomUUID(),agent=randomUUID(),id=randomUUID();
 const actor=(sub)=>signHs256({sub,role:'authenticated',aud:'authenticated',iss:'api-e2e',
    ...(sub===agent?{seller_id:A,seller_role:'support'}:{kimia_team:true}),
    iat:Math.floor(Date.now()/1000),exp:Math.floor(Date.now()/1000)+600},SECRET);
 try{
   await db.query('insert into public.platform_operators(user_id) values($1)',[admin]);
   await db.query("insert into app.kimia_team(user_id,label,email,kind,created_by) values($1,'سرپرست',$2,'lead',$3)",[lead,lead+'@test.invalid',admin]);
   await db.query('insert into app.support_leads(user_id,appointed_by) values($1,$2)',[lead,admin]);
   await db.query("insert into app.kimia_team(user_id,label,email,kind,created_by,supervisor_id) values($1,'مربی فروش',$2,'agent',$3,$4)",[agent,agent+'@test.invalid',admin,lead]);
   await db.query('insert into app.kimia_assignments(person,store) values($1,$2)',[agent,A]);
   await db.query("insert into public.seller_members(seller_id,user_id,role,status) values($1,$2,'support','active')",[A,agent]);
   await db.query('insert into app.growth_coaches(person,approved_by) values($1,$2)',[agent,admin]);
   await db.query("insert into app.growth_requests(id,seller,author,coach,question,reply,answered) values($1,$2,$3,$4,'سؤال آموزشی','پاسخ نمونه',now())",[id,A,seedUuid('user:negarin:owner'),agent]);
   await db.query("insert into app.growth_links(request,due,focus) values($1,current_date,'orders')",[id]);
   await assertPage('/support',actor(agent),'پیگیری با مالک انجام شد');
   await assertPage('/kimia-team',actor(lead),'تعیین تمرین یک‌هفته‌ای');
   await assertPage('/kimia-team',actor(admin),'تصمیم درباره روش‌های اجرا');
   await db.query('update app.growth_requests set revoked=true where id=$1',[id]);
   await assertPage('/kimia-team',actor(lead),'هنوز مالکی پیگیری تعهد');
 }finally{
   await db.query('delete from app.growth_requests where id=$1',[id]);
   await db.query('delete from app.kimia_assignments where person=$1',[agent]);
   await db.query('delete from public.seller_members where user_id=$1',[agent]);
   await db.query('delete from app.support_leads where user_id=$1',[lead]);
   await db.query('delete from app.kimia_team where user_id=any($1::uuid[])',[[agent,lead]]);
   await db.query('delete from public.platform_operators where user_id=$1',[admin]);
   await db.end();
 }
});
