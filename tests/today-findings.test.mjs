import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { asClaims, client, asRole } from './helpers.mjs';
import { todayFindings } from '../src/modules/support/today-findings.ts';
import { rankedFindings } from '../src/modules/support/finding.ts';

test('today offers intake once and only resurfaces reviews when due', async () => {
  const db = client();
  await db.connect();
  const claims = { seller_id: randomUUID(), sub: randomUUID(), role: 'authenticated', seller_role: 'owner' };
  try {
    await asClaims(db, claims, async () => {
      await asRole(db, 'none', async () => {
        await db.query("insert into public.sellers(id,name,industry) values($1,'بدون سابقه','beauty')", [
          claims.seller_id,
        ]);
        await db.query("insert into public.seller_members(seller_id,user_id,role) values($1,$2,'owner')", [
          claims.seller_id,
          claims.sub,
        ]);
      });
      const status = () => todayFindings(db, '2026-12-29');
      assert.equal((await status()).started, false);
      await db.query('insert into public.business_findings(body) values ($1)', [
        { title: 'مشاهده', stage: 'doing', action: 'شمارش', actionDay: '2026-12-29', due: '2026-12-30' },
      ]);
      assert.equal((await status()).actions[0].action, 'شمارش');
      assert.equal((await todayFindings(db, '2026-12-28')).actions.length, 0);
      const insert = async (stage, due, title) =>
        db.query('insert into public.business_findings(body) values ($1)', [
          { stage, due, title, severity: 2, urgency: 1 },
        ]);
      await insert('closed', '2026-12-28', 'بسته');
      await insert('doing', '2027-01-03', 'آینده');
      assert.equal((await status()).actions.length, 1);
      assert.equal((await status()).started, true);
      assert.equal((await status()).count, 0);
      await insert('open', '2026-12-29', 'امروز');
      await insert('doing', '2026-12-27', 'عقب افتاده');
      const s = await status();
      assert.equal(s.count, 2);
      assert.equal(s.title, 'عقب افتاده');
      await db.query('update public.business_findings set body=body||\'{"stage":"closed"}\'::jsonb');
      assert.equal((await status()).count, 0);
      assert.equal((await status()).actions.length, 0);
      assert.equal((await status()).started, true);
    });
  } finally {
    await db.end();
  }
});
test('workflow ranks open findings by due date class, severity and urgency', () => {
  const make = (stage, due, severity) => ({ body: { stage, due, severity, urgency: 2 } });
  const a = make('doing', '2026-12-29', 1),
    b = make('open', '', 3),
    c = make('closed', '2026-12-01', 3);
  assert.deepEqual(rankedFindings([b, c, a], '2026-12-29'), [a, b]);
});
