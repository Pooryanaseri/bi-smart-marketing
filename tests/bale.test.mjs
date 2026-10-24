// Migration 0101 + src/lib/bale.mjs: a customer links their Bale chat by starting the store's link (consent for Bale),
// «لغو» withdraws it; the worker sends by Bale only for a store that prefers it. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { baleInviteLink, baleProvider, parseBaleUpdate } from '../src/lib/bale.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-0000000005e0', role: 'authenticated', seller_id: seller });
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const pub = (sql, params) => asRole(db, 'app_public_actions', () => q1(sql, params));
const two = () => asRole(db, 'none', async () => (await db.query(
  'SELECT id, bale_link_code AS code FROM public.customers WHERE seller_id = $1 AND erased_at IS NULL ORDER BY id LIMIT 2', [A])).rows);
const state = (id) => asRole(db, 'none', () => q1('SELECT bale_chat_id, consent_bale, bale_linked_at FROM public.customers WHERE id = $1', [id]));

test('/start <code> links the chat and records consent (audited); the same chat moves to the customer who used it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [c1, c2] = await two();
    const r = (await pub('SELECT public.bale_link($1, $2) AS r', [c1.code, '123456789'])).r;
    assert.deepEqual(r, { status: 'linked', store: 'پوشاک نگارین' });
    const s = await state(c1.id);
    assert.equal(s.bale_chat_id, '123456789');
    assert.equal(s.consent_bale, true);
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT after ->> 'consent_bale' v FROM public.audit_log
      WHERE seller_id = $1 AND entity = 'customer' ORDER BY seq DESC LIMIT 1`, [A])).v);
    assert.equal(audited, 'true');
    await pub('SELECT public.bale_link($1, $2)', [c2.code, '123456789']);
    assert.equal((await state(c1.id)).consent_bale, false, 'one chat per customer of a store');
    assert.equal((await state(c2.id)).consent_bale, true);
    for (const [code, chat] of [['short', '1'], [c1.code, 'abc'], ['ZZZZZZZZZZ', '1']]) {
      assert.notEqual((await pub('SELECT public.bale_link($1, $2) AS r', [code, chat])).r.status, 'linked');
    }
  });
});

test('«لغو» withdraws consent everywhere the chat is linked; an erased customer cannot be linked and loses the link', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [c1, c2] = await two();
    await pub('SELECT public.bale_link($1, $2)', [c1.code, '555']);
    assert.equal((await pub('SELECT public.bale_unlink($1) AS n', ['555'])).n, 1);
    assert.deepEqual(await state(c1.id), { bale_chat_id: null, consent_bale: false, bale_linked_at: null });
    await pub('SELECT public.bale_link($1, $2)', [c2.code, '777']);
    await db.query('SELECT public.erase_customer($1, $2)', [c2.id, 'درخواست مشتری']);
    assert.equal((await state(c2.id)).consent_bale, false, 'erasure removes the link');
    assert.equal((await pub('SELECT public.bale_link($1, $2) AS r', [c2.code, '777'])).r.status, 'unknown');
  });
});

test('the worker gets chat ids only when the store prefers Bale, and only its own store\'s', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [c1] = await two();
    await pub('SELECT public.bale_link($1, $2)', [c1.code, '999']);
    const log = await asRole(db, 'none', async () => {
      const c = await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days)
        VALUES ($1, 'آزمون بله', 'winback', '{"segments":["At Risk"]}', 'سلام', 'sms', 20, 7) RETURNING id`, [A]);
      return q1(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, idempotency_key)
        VALUES ($1, $2, $3, 'queued', now(), 'bale-test') RETURNING id`, [A, c.id, c1.id]);
    });
    const targets = async (seller) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
      const r = await asRole(db, 'app_worker', async () => (await db.query('SELECT * FROM public.message_bale_targets($1::uuid[])', [[log.id]])).rows);
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
      return r;
    };
    assert.equal((await targets(A)).length, 0, 'store has not chosen Bale');
    assert.equal((await db.query('UPDATE public.messaging_settings SET bale_preferred = true')).rowCount, 1);
    assert.deepEqual((await targets(A)).map((t) => t.chat_id), ['999']);
    assert.equal((await targets(B)).length, 0, 'another store\'s worker');
  });
  for (const fn of ['public.bale_link(text,text)', 'public.bale_unlink(text)', 'public.message_bale_targets(uuid[])']) {
    assert.equal((await q1("SELECT has_function_privilege('authenticated', $1, 'EXECUTE') AS x", [fn])).x, false, fn);
  }
  await asClaims(db, ownerOf(A), async () => {
    // consent for Bale comes only from the customer's own start in the bot, never from a staff edit
    await expectSqlError(db, "UPDATE public.customers SET consent_bale = true WHERE id = (SELECT id FROM public.customers LIMIT 1)", [], '42501');
  });
});

test('bot updates: start with a code, stop words, everything else ignored', () => {
  const up = (text, id = 42) => ({ message: { chat: { id }, text } });
  assert.deepEqual(parseBaleUpdate(up('/start Ab3dE5gH9k')), { kind: 'start', chatId: '42', code: 'Ab3dE5gH9k' });
  assert.equal(parseBaleUpdate(up('/start bad')).kind, 'ignore');
  for (const t of ['لغو', 'لغو۱۱', '/stop', ' STOP ']) assert.equal(parseBaleUpdate(up(t)).kind, 'stop', t);
  assert.equal(parseBaleUpdate(up('سلام')).kind, 'ignore');
  assert.equal(parseBaleUpdate({}).chatId, null);
  assert.equal(parseBaleUpdate(up('/start Ab3dE5gH9k', 'x; drop')).kind, 'ignore');
  assert.equal(baleInviteLink('Ab3dE5gH9k', { BALE_BOT_USERNAME: '@shopbot' }), 'https://ble.ir/shopbot?start=Ab3dE5gH9k');
  assert.equal(baleInviteLink('Ab3dE5gH9k', {}), null);
});

test('the Bale sender: chat id and text in, a unique message id out; failures never throw', async () => {
  let seen;
  const ok = baleProvider({ token: 't', fetchImpl: async (url, init) => { seen = { url, body: JSON.parse(init.body) }; return new Response('{"ok":true,"result":{"message_id":7}}'); } });
  assert.deepEqual(await ok.send({ chatId: '42', text: 'سلام' }), { ok: true, providerMessageId: '42:7' });
  assert.equal(seen.url, 'https://tapi.bale.ai/bott/sendMessage');
  assert.deepEqual(seen.body, { chat_id: '42', text: 'سلام' });
  const bad = baleProvider({ token: 't', fetchImpl: async () => new Response('{"ok":false,"description":"chat not found"}', { status: 400 }) });
  assert.equal((await bad.send({ chatId: '1', text: 'x' })).ok, false);
  const down = baleProvider({ token: 't', fetchImpl: async () => { throw new Error('ECONNRESET'); } });
  assert.match((await down.send({ chatId: '1', text: 'x' })).error, /ECONNRESET/);
});
