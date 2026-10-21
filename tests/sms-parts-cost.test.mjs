// Migration 0057: SMS cost per part (UCS-2 70/67, GSM-7 160/153), including the opt-out link.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { sentText, smsParts } from '../src/lib/sms.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('app.sms_parts counts exactly like src/lib/sms.mjs (the preview the owner sees)', async () => {
  const texts = ['', 'سلام', 'س'.repeat(70), 'س'.repeat(71), 'س'.repeat(134), 'س'.repeat(135), 'سلام 😀'.repeat(20),
    'a'.repeat(160), 'a'.repeat(161), 'Hi {name} [ok] ~ |€^\\'.repeat(9), 'Line1\nLine2'];
  for (const t of texts) {
    for (const base of ['https://a.ir', 'https://example.ir', 'https://app.my-long-store-name.example.ir']) {
      const full = sentText(t, base);
      assert.equal((await q1('SELECT app.sms_parts($1, $2) AS p', [t, full.length - t.length])).p, smsParts(full).parts, `${t.slice(0, 12)} @ ${base}`);
    }
    assert.equal((await q1('SELECT app.sms_parts($1, 0) AS p', [t])).p, smsParts(t).parts, `no footer: ${t.slice(0, 12)}`);
  }
  assert.equal(sentText('', 'https://a.ir').length, 78, 'the lower bound of sms_footer_chars');
});

test('the campaign gate prices every part: a multi-part message costs parts x cost_per_message_sms per treated customer', async () => {
  await asClaims(db, tenant(A), async () => {
    const msg = 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید. ' + 'جزئیات بیشتر در فروشگاه. '.repeat(3);
    const { id } = await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct,
        attribution_window_days, incentive_type, incentive_discount_pct, expected_uplift_pct)
      VALUES ('آزمون بخش پیامک', 'winback', '{"segments": ["At Risk", "Churned"]}', $1, 'sms', 25, 14, 'none', 0, 0) RETURNING id`, [msg]);
    const s = await q1('SELECT cost_per_message_sms::float8 AS c, sms_footer_chars AS f FROM public.messaging_settings');
    const parts = smsParts(msg + 'x'.repeat(s.f)).parts;
    assert.ok(parts >= 3, String(parts));
    const r = (await asRole(db, 'app_worker', () => db.query("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]))).rows[0].r;
    const treated = (await q1("SELECT count(*)::int AS n FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name = 'treatment'", [id])).n;
    assert.ok(treated > 0);
    assert.equal(Number(r.risk?.expected_message_cost ?? r.expected_message_cost), treated * s.c * parts, JSON.stringify(r).slice(0, 300));
  });
});

test('sms_footer_chars cannot be set below the shortest possible link (78)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'UPDATE public.messaging_settings SET sms_footer_chars = 0', [], '23514');
    await db.query('UPDATE public.messaging_settings SET sms_footer_chars = 120');
    assert.equal((await q1('SELECT sms_footer_chars AS f FROM public.messaging_settings')).f, 120);
  });
});
