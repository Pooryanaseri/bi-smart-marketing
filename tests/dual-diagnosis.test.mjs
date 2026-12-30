import { test } from 'node:test';
import assert from 'node:assert/strict';
import { asClaims, client, ownerOf, provisionCoach, expectSqlError, tenant } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { approvedIssues } from '../src/modules/support/confirmation.ts';
import { todayFindings } from '../src/modules/support/today-findings.ts';
import { causes, trials } from '../src/modules/support/causes.ts';
import { keys } from '../src/modules/support/topics.ts';
import { choices } from '../src/modules/support/options.ts';

test('interview covers every topic with distinct hypotheses and sector barriers', () => {
  for (const k of keys) {
    const options = causes(k, []);
    assert.ok(trials[k].every(Boolean));
    assert.ok(options.length >= 3);
    assert.equal(new Set(options).size, options.length);
  }
  assert.ok(causes('convert', choices('jewelry').barriers).includes('ابهام در اجرت'));
  assert.ok(!causes('convert', choices('fashion').barriers).includes('ابهام در اجرت'));
});
test('parallel cases require coach then owner, scoped to visible revision and tenant', async () => {
  const db = client(),
    A = seedUuid('seller:negarin'),
    owner = ownerOf(A);
  await db.connect();
  const set = (c) => db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
  try {
    await asClaims(db, owner, async () => {
      const sub = await provisionCoach(db, '09120000968');
      const coach = { ...owner, sub, seller_role: 'support' };
      await db.query('select public.team_set_support_data($1,true)', [sub]);
      const add = async (body, shared = true) =>
        (
          await db.query('insert into public.business_findings(body,shared) values($1,$2) returning id', [
            { title: 'test', topic: 'sales', stage: 'open', ...body },
            shared,
          ])
        ).rows[0].id;
      const decide = (table) =>
        `insert into public.finding_${table}(finding_id,revision,snapshot,accepted) select id,revision,body,$2 from public.business_findings where id=$1`;
      const vote = decide('votes'),
        check = decide('checks');
      const human = await add({});
      await expectSqlError(db, vote, [human, true], '42501');
      await expectSqlError(db, check, [human, true], '42501');
      await set(coach);
      await db.query(check, [human, true]);
      const signal = await add({ signal: 'افت فروش' });
      const rejected = await add({});
      await expectSqlError(db, vote, [signal, true], '42501');
      await set(owner);
      assert.ok((await todayFindings(db, '2026-12-29')).pending);
      await db.query(vote, [signal, true]);
      await db.query(vote, [human, true]);
      await db.query(vote, [rejected, false]);
      const visible = async () =>
        (await approvedIssues(db))
          .filter((i) => [human, signal, rejected].includes(i.id))
          .map((i) => i.source)
          .sort();
      assert.deepEqual(await visible(), ['مالک', 'داده‌های کسب‌وکار'].sort());
      await set(coach);
      assert.equal((await visible()).length, 2);
      await db.query(
        'update public.business_findings set body=body||\'{"reason":"new"}\'::jsonb,revision=revision+1 where id=$1',
        [signal],
      );
      assert.deepEqual(await visible(), ['مالک']);
      for (const c of [tenant(A), ownerOf(seedUuid('seller:arian')), { ...coach, monitor_visit: true }]) {
        await set(c);
        assert.deepEqual(await visible(), []);
      }
    });
  } finally {
    await db.end();
  }
});

import { overlapsAction } from '../src/modules/support/audience.ts';
test('same work through parallel routes only collides for overlapping audiences and days', () => {
  const a = { group: 'VIP', start: '2026-12-01', end: '2026-12-10', action: 'مرور خرید', ids: ['a', 'b'] };
  assert.ok(overlapsAction(a, { ...a, action: 'مرور  خرید', start: a.end, ids: ['b'] }));
  assert.ok(overlapsAction(a, { ...a, ids: [] }));
  for (const change of [
    { ids: ['c'] },
    { start: '2026-12-11', end: '2026-12-12' },
    { action: 'بررسی موجودی' },
    { group: 'repeat' },
  ])
    assert.equal(overlapsAction(a, { ...a, ...change }), false);
});
