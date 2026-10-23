// Migration 0095 + app/r/[code]: a short link per message; the click is recorded once, only for a message sent in the
// last 30 days and only when it is not a preview or a scanner; the store's chosen page is the destination.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { renderMessage } from '../src/lib/opt-out-token.mjs';
import { sentText, smsParts } from '../src/lib/sms.mjs';
import { countsAsClick, LINK_CODE } from '../src/lib/click.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-0000000005e0', role: 'authenticated', seller_id: seller });
const URL_ = 'https://instagram.com/negarin.shop';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const click = (code, at = null, counted = true) => asRole(db, 'app_public_actions', async () =>
  (await q1('SELECT public.record_click($1, coalesce($2::timestamptz, now()), $3) AS u', [code, at, counted])).u);

/** a campaign with one sent and one queued message (made here: a fresh seed has none sent), and the store's destination */
async function sentMessage(url = URL_) {
  return asRole(db, 'none', async () => {
    await db.query('UPDATE public.messaging_settings SET click_url = $2 WHERE seller_id = $1', [A, url]);
    const c = await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days)
      VALUES ($1, 'آزمون پیوند', 'winback', '{"segments":["At Risk"]}', 'سلام، مجموعه جدید رسیده است.', 'sms', 20, 7) RETURNING id`, [A]);
    const cust = (await db.query('SELECT id FROM public.customers WHERE seller_id = $1 ORDER BY id LIMIT 2', [A])).rows;
    await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, idempotency_key)
      VALUES ($1, $2, $3, 'queued', now(), 'click-test-q')`, [A, c.id, cust[1].id]);
    return q1(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, sent_at, idempotency_key)
      VALUES ($1, $2, $3, 'sent', now() - interval '2 days', now() - interval '2 days', 'click-test-s') RETURNING id, link_code, sent_at`, [A, c.id, cust[0].id]);
  });
}
const clickedAt = (id) => asRole(db, 'none', async () => (await q1('SELECT clicked_at FROM public.campaign_logs WHERE id = $1', [id])).clicked_at);

test('every message has its own short code', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await sentMessage();
    const r = await asRole(db, 'none', () => q1('SELECT count(*)::int n, count(DISTINCT link_code)::int d, bool_and(link_code ~ $1) ok FROM public.campaign_logs', ['^[0-9A-Za-z]{10}$']));
    assert.ok(r.n > 0);
    assert.equal(r.d, r.n);
    assert.equal(r.ok, true);
  });
});

test('a click is recorded once and leads to the store\'s page', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const m = await sentMessage();
    const at = new Date(m.sent_at.getTime() + 3600e3).toISOString();
    assert.equal(await click(m.link_code, at), URL_);
    assert.equal((await clickedAt(m.id)).toISOString(), at);
    const later = new Date(m.sent_at.getTime() + 7200e3).toISOString();
    assert.equal(await click(m.link_code, later), URL_, 'still redirects');
    assert.equal((await clickedAt(m.id)).toISOString(), at, 'the first click stays');
  });
});

test('previews, late clicks, unsent messages and bad codes are not counted', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const m = await sentMessage();
    const soon = new Date(m.sent_at.getTime() + 60e3).toISOString();
    assert.equal(await click(m.link_code, soon, false), URL_, 'a preview is redirected');
    assert.equal(await clickedAt(m.id), null, 'but not counted');
    const late = new Date(m.sent_at.getTime() + 31 * 864e5).toISOString();
    assert.equal(await click(m.link_code, late), URL_);
    assert.equal(await clickedAt(m.id), null, 'after 30 days: not counted');
    const queued = await asRole(db, 'none', () => q1("SELECT link_code FROM public.campaign_logs WHERE seller_id = $1 AND idempotency_key = 'click-test-q'", [A]));
    assert.equal(await click(queued.link_code), null, 'never sent: no destination');
    for (const bad of ['short', 'xxxxxxxxxx', "a' OR '1'='", null]) assert.equal(await click(bad), null, String(bad));
  });
});

test('no destination set: the link leads nowhere and nothing is counted', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const m = await sentMessage(null);
    assert.equal(await click(m.link_code), null);
    assert.equal(await clickedAt(m.id), null);
  });
});

test('destination: https only, owner only, audited; the worker reads only its own store\'s codes', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const bad of ['http://shop.ir', 'javascript:alert(1)', 'https://', 'https://a b.ir']) {
      await expectSqlError(db, 'UPDATE public.messaging_settings SET click_url = $1', [bad], '23514');
    }
    assert.equal((await db.query('UPDATE public.messaging_settings SET click_url = $1', [URL_])).rowCount, 1);
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT after ->> 'click_url' AS u FROM public.audit_log
      WHERE seller_id = $1 AND entity = 'messaging_settings' ORDER BY seq DESC LIMIT 1`, [A])).u);
    assert.equal(audited, URL_);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    assert.equal((await db.query("UPDATE public.messaging_settings SET click_url = 'https://evil.example'")).rowCount, 0, 'staff cannot');
    // the worker of store B asks for store A's messages: nothing
    const ids = (await asRole(db, 'none', () => db.query('SELECT id FROM public.campaign_logs WHERE seller_id = $1', [A]))).rows.map((r) => r.id);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(B))]);
    assert.equal(await asRole(db, 'app_worker', async () => (await db.query('SELECT * FROM public.message_link_codes($1::uuid[])', [ids])).rowCount), 0);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    assert.equal(await asRole(db, 'app_worker', async () => (await db.query('SELECT * FROM public.message_link_codes($1::uuid[])', [ids])).rowCount), ids.length);
    assert.equal(await asRole(db, 'app_worker', async () => (await q1('SELECT public.store_click_url() AS u')).u), URL_);
  });
  for (const role of ['anon', 'authenticated']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.record_click(text,timestamptz,boolean)', 'EXECUTE') AS x", [role])).x, false, role);
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.message_link_codes(uuid[])', 'EXECUTE') AS x", [role])).x, false, role);
  }
});

test('the message carries the link before the opt-out line; the preview counts it', () => {
  const secret = 'test-opt-out-secret-0123456789abcdef-xyz';
  const logId = '11111111-2222-4333-8444-555555555555';
  const t = renderMessage('سلام', { baseUrl: 'https://bi.example/', logId, secret, linkCode: 'Ab3dE5gH9k' });
  const lines = t.split('\n');
  assert.equal(lines[1], 'https://bi.example/r/Ab3dE5gH9k');
  assert.match(lines[2], /^لغو دریافت پیام: https:\/\/bi\.example\/u\//);
  assert.equal(renderMessage('سلام', { baseUrl: 'https://bi.example', logId, secret }).split('\n').length, 2, 'no link without a code');
  const base = 'https://bi.example';
  assert.equal(sentText('سلام', base, true).length - sentText('سلام', base).length, `\n${base}/r/`.length + 10);
  assert.ok(smsParts(sentText('سلام', base, true)).parts >= smsParts(sentText('سلام', base)).parts);
  assert.ok(LINK_CODE.test('Ab3dE5gH9k') && !LINK_CODE.test('Ab3dE5gH9'));
});

test('a click counts only from a person\'s browser', () => {
  const phone = 'Mozilla/5.0 (Linux; Android 13; SM-A536E) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';
  assert.equal(countsAsClick('GET', phone), true);
  assert.equal(countsAsClick('HEAD', phone), false);
  for (const ua of [null, 'TelegramBot (like TwitterBot)', 'WhatsApp/2.23.20.0', 'facebookexternalhit/1.1', 'curl/8.4.0', 'Mozilla/5.0 (compatible; Googlebot/2.1)']) {
    assert.equal(countsAsClick('GET', ua), false, String(ua));
  }
});
