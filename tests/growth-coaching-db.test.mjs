import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { client, asClaims, asRole, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
test('private coaching journal, version lock, assigned qualified coach, revocation and review', async () => {
  const db = client();
  await db.connect();
  const admin = randomUUID(),
    coach = randomUUID();
  const agent = { sub: coach, role: 'authenticated', seller_id: a };
  const operator = { sub: admin, role: 'authenticated', kimia_team: true };
  const q = async (s, p = []) => (await db.query(s, p)).rows[0]?.r;
  const set = (c) => db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
  const read = (mode = 'full') => q('SELECT public.growth_read($1) r', [mode]);
  const sql = 'SELECT public.growth_write($1,$2,$3)';
  const write = (...args) => db.query(sql, args);
  try {
    await asClaims(db, ownerOf(a), async () => {
      await asRole(db, 'none', async () => {
        await db.query('INSERT INTO public.platform_operators(user_id) VALUES($1)', [admin]);
        await db.query(
          "INSERT INTO app.kimia_team(user_id,label,email,kind,created_by) VALUES($1,'مربی آزمایشی',$2,'agent',$3)",
          [coach, coach + '@test.invalid', admin],
        );
        await db.query('INSERT INTO app.kimia_assignments(person,store) VALUES($1,$2)', [coach, a]);
        await db.query(
          "INSERT INTO public.seller_members(seller_id,user_id,role,status) VALUES($1,$2,'support','active')",
          [a, coach],
        );
      });
      const date = await q("SELECT (now() AT TIME ZONE 'Asia/Tehran')::date::text AS r");
      const rev = (await read()).revision;
      await expectSqlError(db, 'SELECT * FROM app.growth_history', [], '42501');
      await write('profile', rev, { vision: 'فقط برای من' });
      await write('start', rev + 1, {
        action: 'ارتباط با مشتری',
        target: 3,
        due: date,
        forecastRecord: { net: 12345 },
        groups: { sensitive: 'hidden' },
      });
      await expectSqlError(db, sql, ['check', rev + 1, { done: 2 }], 'P0001');
      await expectSqlError(db, sql, ['check', rev + 2, { done: 4 }], '22023');
      await write('check', rev + 2, { done: 2, barrier: 'time' });
      await write('check', rev + 3, { done: 3, barrier: 'none' });
      assert.equal((await read()).active.checks[0].done, 3);
      assert.ok((await read()).coaches.some((x) => x.id === coach));
      await set(tenant(a));
      await expectSqlError(db, "SELECT public.growth_read('brief')", [], '42501');
      await set(ownerOf(b));
      assert.notEqual((await read()).profile.vision, 'فقط برای من');
      await set(agent);
      await expectSqlError(db, 'SELECT public.growth_team($1,true)', [coach], '42501');
      await set(operator);
      await expectSqlError(db, 'SELECT public.growth_team($1,true)', [coach], '42501');
      await set(ownerOf(a));
      assert.ok((await read()).coaches.some((x) => x.id === coach));
      await write('ask', 0, { id: coach, text: 'پرسش عمومی' });
      const id = (await read()).requests.find((x) => x.question === 'پرسش عمومی').id;
      await set(agent);
      assert.deepEqual(Object.keys((await read('inbox'))[0]).sort(), ['id', 'question', 'sent']);
      await expectSqlError(db, "SELECT public.growth_read('full')", [], '42501');
      await expectSqlError(db, sql, ['check', rev + 4, { done: 0 }], '42501');
      await asRole(db, 'none', () =>
        db.query("UPDATE public.seller_members SET support_blocks=ARRAY['goal'] WHERE user_id=$1", [coach]),
      );
      assert.equal(await read('inbox'), null);
      await expectSqlError(db, sql, ['reply', 0, { id, text: 'پاسخ' }], '42501');
      await asRole(db, 'none', () =>
        db.query("UPDATE public.seller_members SET support_blocks='{}' WHERE user_id=$1", [coach]),
      );
      await write('reply', 0, { id, text: 'پاسخ مجاز' });
      await set(ownerOf(a));
      assert.equal((await read()).requests[0].reply, 'پاسخ مجاز');
      await write('ask', 0, { id: coach, text: 'پرسش دیگر' });
      await write('revoke', 0, { id: (await read()).requests.find((x) => !x.reply).id });
      await set(agent);
      assert.deepEqual(await read('inbox'), []);
      await set(ownerOf(a));
      await write('review', rev + 4, { decision: 'adapt', lesson: 'درس جلسه' });
      const j = await read();
      assert.equal(j.active, null);
      assert.equal(j.history[0].done, 3);
      assert.equal(j.outcomeHistory[0].forecastRecord.net, 12345);
      assert.equal(j.outcomeHistory[0].groups, undefined);
      assert.equal((await read('brief')).outcomeHistory, undefined);
      await set(ownerOf(b));
      assert.ok(!(await read()).outcomeHistory.some((x) => x.forecastRecord?.net === 12345));
      await set(operator);
      await asRole(db,'none',()=>db.query('update app.kimia_assignments set paused=true where person=$1',[coach]));
      await set(ownerOf(a));
      assert.equal(
        (await read()).coaches.some((x) => x.id === coach),
        false,
      );
    });
  } finally {
    await db.end();
  }
});
