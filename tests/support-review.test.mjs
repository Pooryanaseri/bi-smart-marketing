import { provisionCoach } from './helpers.mjs';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
test('access gates, confidential escalation, response, reopening, rating and immediate supervisor revocation', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const q = async (sql, params = []) => (await db.query(sql, params)).rows[0];
      const login = (claims) => q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(claims)]);
      const agent = await provisionCoach(db,'09121117888');
      const sup = { ...tenant(a), sub: agent, seller_role: 'support' };
      const manager = ownerOf(b),
        lead = tenant(b);
      await asRole(db, 'none', () =>
        q('insert into public.platform_operators(user_id) values($1) on conflict do nothing', [manager.sub]),
      );
      const see = async (monitor) => (await q('select public.support_overview($1) v', [monitor])).v;
      const act = 'select public.support_manage($1,$2) id';
      const send = async (op, p) => (await q(act, [op, p])).id;
      const toggle = 'select public.support_permissions($1,$2,$3)';
      assert.equal((await see(false)).agents.find((x) => x.id === agent).entry, true);
      await q(toggle, [agent, ['tasks', 'customers', 'activation'], false]);
      const id = await send('file', { person: agent, message: 'بررسی تأخیر پشتیبانی' });
      await login(sup);
      assert.equal((await q('select app.support_may_enter_data() ok')).ok, false);
      await expectSqlError(db, toggle, [agent, [], true], '42501');
      await expectSqlError(db, 'select public.support_overview(false)', [], '42501');
      await expectSqlError(db, 'select public.support_overview(true)', [], '42501');
      await expectSqlError(db, "select public.support_task_done('tools_review',current_date,2,null)", [], '42501');
      await expectSqlError(db, 'select public.support_activate_subscription($1)', [id], '42501');
      await expectSqlError(db, 'select public.support_scan()', [], '42501');
      await asRole(db, 'none', () =>
        q(
          "update app.support_cases set updated_at=now()-interval '30 hours', created_at=now()-interval '80 hours' where id=$1",
          [id],
        ),
      );
      await asRole(db, 'app_worker', async () => {
        await q('select public.support_scan()');
        await q('select public.support_scan()');
      });
      await login(manager);
      const review = await see(true);
      assert.ok(review.scan && review.trend[0].overdue >= 1 && review.trend[0].unanswered >= 1);
      assert.ok(review.cases.find((x) => x.id === id).late);
      assert.equal((await see(false)).cases?.some((x) => x.id === id) ?? false, false);
      await send('phone', { message: '02112345678' });
      await send('appoint', { person: lead.sub });
      await send('appoint', { person: agent });
      await login(sup);
      assert.equal((await see(true)).cases?.some((x) => x.id === id) ?? false, false);
      await expectSqlError(db, act, ['resolved', { id, message: 'self' }], '42501');
      await login(lead);
      assert.equal((await see(true)).cases.find((x) => x.id === id).state, 'open');
      await expectSqlError(db, act, ['appoint', { person: agent }], '42501');
      await send('review', { id, message: 'در حال بررسی' });
      await send('resolved', { id, message: 'حل مشکل' });
      await login(ownerOf(a));
      assert.equal((await see(false)).phone, '02112345678');
      await send('reopen', { id, message: 'تکرار مشکل' });
      await login(manager);
      await send('resolved', { id, message: 'رفع نهایی' });
      await send('remove', { person: lead.sub });
      await login(lead);
      await expectSqlError(db, 'select public.support_overview(true)', [], '42501');
      await login(ownerOf(a));
      await send('rate', { id, score: 4 });
      const ticket = (await see(false)).cases.find((x) => x.id === id);
      assert.equal(ticket.history.length, 4);
      assert.equal(ticket.score, 4);
      await q(toggle, [agent, [], true]);
      await login(sup);
      assert.equal((await q('select app.support_may_enter_data() ok')).ok, true);
    });
  } finally {
    await db.end();
  }
});
