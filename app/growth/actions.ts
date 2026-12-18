'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { businessToday } from '@/lib/as-of';
import { tracks, barriers, sectors, periods, decisions, plusDays, readFields } from '@/lib/coaching.mjs';
import { evidence } from '@/modules/coaching';
import { claimsFor } from '@/modules/support';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';

export async function saveGrowth(form: FormData) {
  return guarded(async () => {
    const { text, integer, key } = readFields(form);
    const op = key('op', {
      profile: 1,
      start: 1,
      check: 1,
      review: 1,
      ask: 1,
      revoke: 1,
      reply: 1,
      approve: 1,
      remove: 1,
    });
    const team = op === 'approve' || op === 'remove';
    const route = team ? '/kimia-team' : op === 'reply' ? '/support' : '/growth';
    const c = await getSessionClaims(route);
    if (!c) redirect('/login');
    const uuid = (field: string) => {
      const s = text(field);
      if (!/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(s)) throw new Error('شناسه معتبر نیست.');
      return s;
    };
    if (team) {
      await withTenant(c, (db) => db.query('SELECT public.growth_team($1,$2)', [uuid('id'), op === 'approve']));
    } else {
      if (c.seller_role !== (op === 'reply' ? 'support' : 'owner')) throw new Error('اجازه این کار را ندارید.');
      const store = uuid('store');
      if (op !== 'reply' && store !== c.seller_id) throw new Error('فروشگاه تغییر کرده است. صفحه را تازه کن.');
      await withTenant(op === 'reply' ? claimsFor(c, store) : c, async (db) => {
        let data: object;
        switch (op) {
          case 'profile':
            data = {
              minutes: integer('minutes', 1, 1440),
              team: integer('team', 1, 100000),
              sector: key('sector', sectors),
              budget: text('budget') ? integer('budget', 0, 1e14) : null,
              vision: text('vision', 300),
              constraint: text('constraint', 300),
              skills: Object.fromEntries(Object.keys(tracks).map((k) => [k, integer('skill_' + k, 0, 3)])),
            };
            break;
          case 'start': {
            const period = key('period', periods);
            data = {
              period,
              due: plusDays(businessToday(), periods[period][1] - 1),
              focus: key('focus', tracks),
              action: text('action', 180, 3),
              target: integer('target', 1, 10000),
              unit: text('unit', 30, 1),
              responsible: text('responsible', 60, 2),
              confidence: integer('confidence', 1, 10),
              reality: text('reality', 300, 3),
              trigger: text('trigger', 180, 3),
              fallback: text('fallback', 240, 3),
              expect: text('expect', 180, 3),
              baseline: (await evidence(db)).snapshot,
            };
            break;
          }
          case 'check':
            data = { done: integer('done', 0, 10000), barrier: key('barrier', barriers), note: text('note', 300) };
            break;
          case 'review':
            data = {
              outcome: key('outcome', { met: 1, partial: 1, miss: 1, unknown: 1 }),
              lesson: text('lesson', 500, 3),
              decision: key('decision', decisions),
              result: (await evidence(db)).snapshot,
            };
            break;
          case 'ask':
          case 'reply':
            data = { id: uuid('id'), text: text('text', 600, 3) };
            break;
          case 'revoke':
            data = { id: uuid('id') };
            break;
          default:
            throw new Error('عملیات نامعتبر است.');
        }
        await db.query('SELECT public.growth_write($1,$2,$3::jsonb)', [
          op,
          op === 'reply' ? 0 : integer('revision', 0, 2147483647),
          data,
        ]);
      });
    }
    for (const p of ['/', '/growth', '/assistant', '/support', '/kimia-team']) revalidatePath(p);
    redirect(route + '?done=' + op + (op === 'ask' || op === 'revoke' ? '#human' : ''));
  });
}
