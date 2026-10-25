// Migration 0129: the win-back prepared with one tap on «پول خوابیده» always waits for the owner (owner_review),
// even with a low risk score and no discount; an ordinary win-back with the same risk does not. Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const MSG = 'سلام، مدتی است به پوشاک نگارین سر نزده‌اید و جایتان خالی است. کالاهای تازه رسیده؛ خوشحال می‌شویم دوباره ببینیمتان.';
const make = async (rules) => (await db.query(`INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, message, tone, channel, incentive_type, control_group_pct, attribution_window_days)
  VALUES ('آزمون بازگشت', 'winback', '{"segments": ["At Risk"]}', $1, $2, 'friendly', 'sms', 'none', 20, 14) RETURNING id`, [rules, MSG])).rows[0].id;

test('from «پول خوابیده»: waits for the owner whatever its risk; the same campaign made otherwise does not', async () => {
  await asClaims(db, tenant(A), async () => {
    const mine = await make({ source: 'money_finder' });
    await db.query('SELECT public.submit_campaign($1)', [mine]);
    const c = (await db.query('SELECT status, risk FROM public.campaigns WHERE id = $1', [mine])).rows[0];
    assert.equal(c.status, 'pending_approval');
    assert.ok(c.risk.approval_triggers.includes('owner_review'));
    const other = await make({});
    await db.query('SELECT public.submit_campaign($1)', [other]);
    const o = (await db.query('SELECT risk FROM public.campaigns WHERE id = $1', [other])).rows[0];
    assert.ok(!(o.risk.approval_triggers ?? []).includes('owner_review'));
  });
});
