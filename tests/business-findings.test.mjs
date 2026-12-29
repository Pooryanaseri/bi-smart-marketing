import { provisionCoach } from './helpers.mjs';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { priority, readFinding, parseReport, template } from '../src/modules/support/finding.ts';

test('plain text, template and Persian custom issues survive import', () => {
  assert.equal(parseReport('گزارش\nسطر دوم').detail, 'گزارش\nسطر دوم');
  assert.equal(
    parseReport(template.replace('عنوان مسئله： ', 'عنوان مسئله： قرارداد اجاره')).title,
    'قرارداد اجاره',
  );
  const f = new FormData();
  for (const [k, v] of Object.entries({
    title: 'هزینه اجاره',
    severity: 3,
    urgency: 2,
    confidence: 1,
    stage: 'open',
    impact: 'profit',
    topic: 'other',
  }))
    f.set(k, v);
  const b = readFinding(f);
  assert.equal(b.title, 'هزینه اجاره');
  f.set('stage', 'doing');
  assert.throws(() => readFinding(f));
  f.set('stage', 'closed');
  assert.throws(() => readFinding(f));
  f.set('stage', 'open');
  f.set('due', '2026-02-31');
  assert.throws(() => readFinding(f));
});
test('unverified observations, conflicts, due dates and reviews affect priority', () => {
  const b = {
    title: 'آموزش فروش',
    detail: '',
    severity: 3,
    urgency: 3,
    confidence: 3,
    topic: 'other',
    stage: 'open',
    example: 'مشاهده',
    action: 'آموزش',
  };
  const rows = [{ body: b, origin: 'support' }];
  const top = priority(rows, '2026-12-28', 'reach');
  assert.equal(top.topic, 'team');
  assert.equal(top.mismatch, true);
  assert.match(top.next, /فرضیه/);
  rows.push({ body: { ...b, title: 'سررسید', severity: 1, urgency: 1, due: '2026-12-27' }, origin: 'owner' });
  assert.equal(priority(rows, '2026-12-28').first.body.title, 'سررسید');
  rows.forEach((r) => (r.body.stage = 'closed'));
  assert.equal(priority(rows, '2026-12-28'), null);
});
test('coach starts alone, private notes stay private, sharing is reversible, access is tenant-bound', async () => {
  const db = client();
  await db.connect();
  const A = seedUuid('seller:negarin'),
    B = seedUuid('seller:arian');
  const set = (c) => db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
  const list = async () =>
    (
      await db.query(
        "select body->>'title' title from public.business_findings where saved >= transaction_timestamp() order by title",
      )
    ).rows.map((r) => r.title);
  const sql = 'insert into public.business_findings(body,shared) values ($1,$2)';
  const add = (title, shared) => db.query(sql, [{ title }, shared]);
  try {
    await asClaims(db, ownerOf(A), async () => {
      const sub = (await provisionCoach(db,'09120000971').then(u=>({rows:[{u}]}))).rows[0].u;
      const coach = { ...ownerOf(A), sub, seller_role: 'support' };
      await db.query('select public.team_set_support_data($1,true)', [sub]);
      await set(coach);
      await add('coach-private', false);
      await add('coach-public', true);
      await set(ownerOf(A));
      assert.deepEqual(await list(), ['coach-public']);
      assert.equal(
        (
          await db.query(
            'update public.business_findings set shared=false where saved >= transaction_timestamp()',
          )
        ).rowCount,
        0,
      );
      await add('owner-private', false);
      await add('owner-public', true);
      await set(coach);
      assert.deepEqual(await list(), ['coach-private', 'coach-public', 'owner-public']);
      await db.query(
        'update public.business_findings set shared=false where saved >= transaction_timestamp()',
      );
      await set(ownerOf(A));
      assert.deepEqual(await list(), ['owner-private', 'owner-public']);
      await db.query('select public.team_set_support_data($1,false)', [sub]);
      await set(coach);
      await expectSqlError(db, sql, [{ title: 'blocked' }, false], '42501');
      for (const c of [
        tenant(A),
        ownerOf(B),
        { ...coach, seller_id: B },
        { ...coach, monitor_visit: true },
      ]) {
        await set(c);
        assert.deepEqual(await list(), []);
      }
    });
  } finally {
    await db.end();
  }
});

test('goal gaps break ties without replacing an overdue item', () => {
  const b = { title: 'مسئله', detail: '', severity: 2, urgency: 2, topic: 'other', stage: 'open' };
  const rows = ['profit', 'revenue'].map((impact) => ({ body: { ...b, impact }, origin: 'owner' }));
  const goal = { revenueLeft: 300, profitLeft: 0 };
  assert.equal(priority(rows, '2026-12-28', 'unknown', goal).first.body.impact, 'revenue');
  rows[0].body.due = '2026-12-27';
  assert.equal(priority(rows, '2026-12-28', 'unknown', goal).first.body.impact, 'profit');
});
