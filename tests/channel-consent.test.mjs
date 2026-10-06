// Migration 0022: separate consent per channel (PDF §3 consent_for_sms / consent_for_email, §19).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const consentOf = (id) => q1('SELECT consent_sms, consent_email, marketing_consent FROM public.customers WHERE id = $1', [id]);
const pick = (where) => q1(`SELECT id, code FROM public.customers WHERE ${where} AND erased_at IS NULL AND NOT archived_for_marketing ORDER BY code LIMIT 1`);
const w = async (sql, params) => asRole(db, 'app_worker', async () => (await q1(sql, params)).r);

test('marketing_consent always equals "SMS or email"; older writers keep working', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const drift = await asRole(db, 'none', () => q1(
      'SELECT count(*)::int n FROM public.customers WHERE marketing_consent <> (consent_sms OR consent_email)'));
    assert.equal(drift.n, 0);
    const [a, b] = (await db.query(
      'SELECT id FROM public.customers WHERE consent_sms AND consent_email AND erased_at IS NULL ORDER BY code LIMIT 2')).rows;
    // a general "no" (erasure, older code) turns every channel off
    await db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [a.id]);
    assert.deepEqual(await consentOf(a.id), { consent_sms: false, consent_email: false, marketing_consent: false });
    // one channel off: still contactable on the other
    await db.query('UPDATE public.customers SET consent_sms = false WHERE id = $1', [b.id]);
    assert.deepEqual(await consentOf(b.id), { consent_sms: false, consent_email: true, marketing_consent: true });
    await db.query('UPDATE public.customers SET consent_email = false WHERE id = $1', [b.id]);
    assert.equal((await consentOf(b.id)).marketing_consent, false);
  });
});

test('no channel can be re-granted directly, not even by setting the consent-source GUC', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await pick('NOT marketing_consent');
    await db.query("SELECT set_config('app.consent_source', 'owner_evidence', true)");
    await expectSqlError(db, 'UPDATE public.customers SET consent_sms = true WHERE id = $1', [c.id], '42501');
    await expectSqlError(db, 'UPDATE public.customers SET consent_email = true WHERE id = $1', [c.id], '42501');
    await expectSqlError(db, 'UPDATE public.customers SET marketing_consent = true WHERE id = $1', [c.id], '42501');
  });
});

test('set_channel_consent: any member withdraws; only the owner grants, with evidence; every change is logged', async () => {
  for (const role of ['anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.set_channel_consent(uuid,text,boolean,text)', 'EXECUTE') AS x", [role])).x, false);
  }
  const call = (id, ch, granted, ev) => q1('SELECT public.set_channel_consent($1, $2, $3, $4) AS r', [id, ch, granted, ev]);
  await asClaims(db, tenant(A), async () => {
    const c = await pick('NOT marketing_consent');
    await expectSqlError(db, 'SELECT public.set_channel_consent($1, $2, true, $3)', [c.id, 'sms', 'فرم امضاشده شماره ۱۲'], '42501');
    const on = await pick('consent_sms AND consent_email');
    const r = (await call(on.id, 'email', false, null)).r;
    assert.deepEqual(r, { consent_sms: true, consent_email: false, marketing_consent: true });
    const ev = await q1('SELECT source, consent_sms, consent_email FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC, id DESC LIMIT 1', [on.id]);
    assert.deepEqual(ev, { source: 'staff', consent_sms: true, consent_email: false });
  });
  await asClaims(db, ownerOf(A), async () => {
    const c = await pick('NOT marketing_consent');
    await expectSqlError(db, 'SELECT public.set_channel_consent($1, $2, true, $3)', [c.id, 'sms', ' '], '22023');
    await expectSqlError(db, 'SELECT public.set_channel_consent($1, $2, true, $3)', [c.id, 'push', 'فرم امضاشده شماره ۱۲'], '22023');
    const r = (await call(c.id, 'sms', true, 'فرم امضاشده شماره ۱۲')).r;
    assert.deepEqual(r, { consent_sms: true, consent_email: false, marketing_consent: true });
    const ev = await q1('SELECT source, evidence, consent_sms, consent_email FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC, id DESC LIMIT 1', [c.id]);
    assert.deepEqual(ev, { source: 'owner_evidence', evidence: 'فرم امضاشده شماره ۱۲', consent_sms: true, consent_email: false });
    // archived for marketing: never re-granted; another seller's customer: not found
    await asRole(db, 'none', () => db.query('UPDATE public.customers SET archived_for_marketing = true WHERE id = $1', [c.id]));
    await expectSqlError(db, 'SELECT public.set_channel_consent($1, $2, true, $3)', [c.id, 'email', 'فرم امضاشده شماره ۱۲'], 'P0002');
    const other = await asRole(db, 'none', () => q1('SELECT id FROM public.customers WHERE seller_id = $1 AND NOT marketing_consent LIMIT 1', [B]));
    await expectSqlError(db, 'SELECT public.set_channel_consent($1, $2, true, $3)', [other.id, 'sms', 'فرم امضاشده شماره ۱۲'], 'P0002');
  });
});

/** A low-risk campaign of the given channel for At Risk / Churned customers (inserted as the owner). */
const newCampaign = async (channel) => (await q1(
  `INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days)
   VALUES ($1, 'winback', '{"segments":["At Risk","Churned"]}', 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', $2, 20, 7)
   RETURNING id`, [`کانال ${channel}`, channel])).id;
const assignment = (campaign, customer) => q1(
  'SELECT group_name, exclusion_reason FROM public.campaign_assignments WHERE campaign_id = $1 AND customer_id = $2', [campaign, customer]);

test('each campaign reaches only customers who agreed to its channel', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const sms = await newCampaign('sms');
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [sms])).accepted, true);
    const { customer_id: who } = await q1(
      "SELECT customer_id FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name <> 'excluded' ORDER BY customer_id LIMIT 1", [sms]);
    // the same customer agreed to SMS only
    await db.query('UPDATE public.customers SET consent_email = false WHERE id = $1', [who]);
    const email = await newCampaign('email');
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [email])).accepted, true);
    assert.deepEqual(await assignment(email, who), { group_name: 'excluded', exclusion_reason: 'no_consent' });
    assert.notEqual((await assignment(sms, who)).group_name, 'excluded');
    // nobody in the email campaign lacks email consent
    const bad = await q1(`SELECT count(*)::int n FROM public.campaign_assignments a JOIN public.customers c ON c.id = a.customer_id
      WHERE a.campaign_id = $1 AND a.group_name <> 'excluded' AND NOT c.consent_email`, [email]);
    assert.equal(bad.n, 0);
  });
});

test('withdrawing SMS after approval suppresses that SMS even though email consent remains', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const id = await newCampaign('sms');
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id])).status, 'approved');
    const { customer_id: who } = await q1(
      "SELECT a.customer_id FROM public.campaign_assignments a JOIN public.customers c ON c.id = a.customer_id WHERE a.campaign_id = $1 AND a.group_name = 'treatment' AND c.consent_email LIMIT 1", [id]);
    await db.query('UPDATE public.customers SET consent_sms = false WHERE id = $1', [who]);
    assert.equal((await consentOf(who)).marketing_consent, true, 'still contactable by email');
    assert.equal((await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z') AS r", [id])).dispatched, true);
    const log = await q1('SELECT status, suppression_reason FROM public.campaign_logs WHERE campaign_id = $1 AND customer_id = $2', [id, who]);
    assert.deepEqual(log, { status: 'suppressed', suppression_reason: 'consent_withdrawn' });
  });
});

test('smart suggestions (SMS) need SMS consent: email-only customers get none', async () => {
  await asClaims(db, JOB(A), async () => {
    await asRole(db, 'none', async () => {
      await clearSuggestions(db);
      await db.query('UPDATE public.customers SET consent_sms = false WHERE seller_id = $1 AND consent_sms', [A]);
    }, 'app_worker');
    await asRole(db, 'app_worker', () => db.query('SELECT public.generate_suggestions($1::date)', [SEED_ANCHOR]), 'app_worker');
    const rows = await asRole(db, 'none', async () => (await db.query(
      "SELECT engine, suggestion_type FROM public.smart_suggestions WHERE seller_id = $1", [A])).rows, 'app_worker');
    assert.equal(rows.filter((s) => s.engine === 'customer' || s.suggestion_type === 'cross_sell').length, 0);
    assert.ok(rows.some((s) => s.engine === 'inventory'), 'inventory alerts are not messages and still appear');
  }, 'app_worker');
});

test('import: optional per-channel columns; a general "no" wins; an import never grants', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const on = await pick('consent_sms AND consent_email');
    const off = await pick('NOT marketing_consent');
    const r = (await q1('SELECT public.import_batch($1, $2, $3::jsonb, false) AS r', ['customers', 'consent-0022-01', JSON.stringify([
      { code: 'CH-001', consent_sms: 'بله', consent_email: 'خیر' },
      { code: 'CH-002', marketing_consent: 'بله' },
      { code: 'CH-003', marketing_consent: 'خیر', consent_sms: 'بله' },
      { code: on.code, consent_sms: 'خیر' },
      { code: off.code, consent_email: 'بله' },
    ])])).r;
    assert.ok(r.batch_id);
    const by = async (code) => q1('SELECT consent_sms, consent_email, marketing_consent FROM public.customers WHERE code = $1', [code]);
    assert.deepEqual(await by('CH-001'), { consent_sms: true, consent_email: false, marketing_consent: true });
    assert.deepEqual(await by('CH-002'), { consent_sms: true, consent_email: true, marketing_consent: true });
    assert.deepEqual(await by('CH-003'), { consent_sms: false, consent_email: false, marketing_consent: false });
    assert.deepEqual(await by(on.code), { consent_sms: false, consent_email: true, marketing_consent: true });
    assert.deepEqual(await by(off.code), { consent_sms: false, consent_email: false, marketing_consent: false });
    const warn = await q1("SELECT count(*)::int n FROM public.import_errors WHERE batch_id = $1 AND code = 'consent_not_granted_by_import'", [r.batch_id]);
    assert.equal(warn.n, 1);
  });
});
