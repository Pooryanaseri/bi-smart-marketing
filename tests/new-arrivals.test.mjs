// Migration 0124: new arrivals go to VIP customers first, only after the owner approves; the ordinary campaign rules
// (consent, holdout, control group, no fake urgency) apply. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const MSG = 'مشتری ویژه گرامی، کالاهای تازه پوشاک نگارین رسید. پیش از دیگران به شما خبر می‌دهیم.';

test('staff prepare it, it waits for the owner even with a low risk score; VIP only, with a control group', async () => {
  await asClaims(db, tenant(A), async () => {
    const ids = (await db.query('SELECT id FROM public.products WHERE is_active ORDER BY created_at DESC LIMIT 2')).rows.map((r) => r.id);
    const pv = (await q1('SELECT public.new_arrivals_preview() AS p')).p;
    assert.ok(Number(pv.vip) >= Number(pv.vip_reachable));
    const r = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [ids, MSG])).r;
    assert.equal(r.status, 'pending_approval');
    const c = await q1('SELECT objective, audience, incentive_type, control_group_pct, requires_approval, risk FROM public.campaigns WHERE id = $1', [r.campaign_id]);
    assert.deepEqual([c.objective, c.audience.segments, c.incentive_type, c.control_group_pct, c.requires_approval], ['new_arrivals', ['VIP'], 'none', 20, true]);
    assert.ok(c.risk.approval_triggers.includes('owner_review'));
    const seg = (await db.query("SELECT DISTINCT segment FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name <> 'excluded'", [r.campaign_id])).rows.map((x) => x.segment);
    assert.ok(seg.every((s) => s === 'VIP'));
    // staff cannot approve it
    await expectSqlError(db, 'SELECT public.decide_campaign($1, true, NULL)', [r.campaign_id], '42501');
    // fake urgency or scarcity is refused like in every campaign
    const bad = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [ids, 'کالای تازه رسید، فقط تا امروز و تعداد محدود!'])).r;
    assert.equal(bad.accepted, false);
    await expectSqlError(db, 'SELECT public.new_arrivals_campaign($1, $2)', [[], MSG], '22023');
    await expectSqlError(db, 'SELECT public.new_arrivals_campaign($1, $2)', [['00000000-0000-0000-0000-000000000000'], MSG], 'P0002');
  });
});

test('the owner approves it; then it can be sent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const ids = (await db.query('SELECT id FROM public.products WHERE is_active LIMIT 1')).rows.map((r) => r.id);
    const r = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [ids, MSG])).r;
    assert.equal(r.status, 'pending_approval');
    await db.query('SELECT public.decide_campaign($1, true, $2)', [r.campaign_id, 'تأیید آزمون']);
    assert.equal((await q1('SELECT status FROM public.campaigns WHERE id = $1', [r.campaign_id])).status, 'approved');
  });
});

test('the same new arrivals prepared twice: one card waits for the owner, not two (0128)', async () => {
  await asClaims(db, tenant(A), async () => {
    const ids = (await db.query('SELECT id FROM public.products WHERE is_active ORDER BY created_at DESC LIMIT 2')).rows.map((r) => r.id);
    const a = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [ids, MSG])).r;
    const b = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [[...ids].reverse(), MSG])).r;
    assert.equal(b.campaign_id, a.campaign_id);
    assert.equal(b.duplicate, true);
    // different text is a different message
    const c = (await q1('SELECT public.new_arrivals_campaign($1, $2) AS r', [ids, `${MSG} خوش آمدید.`])).r;
    assert.notEqual(c.campaign_id, a.campaign_id);
  });
});
