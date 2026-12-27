'use server';
import { capacityFor, storeGoal } from '@/modules/acquisition/daily';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { guarded } from '@/lib/flash';
import { targets, coach, compare, integer, type Spec } from '@/lib/acquisition-plan';
import { currentPlan, progress, installed } from '@/modules/acquisition/plan';
import { isChannel } from '@/modules/acquisition';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';

const path = '/acquisition/plan';
export async function planAction(form: FormData) {
  await guarded(async () => {
    const claims = await getSessionClaims(path);
    if (claims?.seller_role !== 'owner') redirect('/');
    const day = businessToday();
    const get = (k: string) => String(form.get(k) ?? '').trim();
    const num = (k: string) => integer(get(k)) ?? -1;
    const op = get('op');
    const outcome = await withTenant(claims, async (db) => {
      if (day !== analyticsAsOf() || day !== get('day') || !(await installed(db))) return 'stale';
      const starting = op === 'start' || op === 'launch';
      if (!starting && !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(get('id'))) return 'invalid';
      const plan = await currentPlan(db, day, true, starting ? null : get('id'));
      if (op === 'start' || op === 'launch') {
        if (plan) return 'stale';
        const channel = get('channel');
        if (!isChannel(channel)) return 'invalid';
        const spec: Spec = {
          measureDays: (await db.query('select app.purchase_window($1::date) w', [day])).rows[0].w,
          channel,
          anchor: get('anchor'),
          audience: get('audience'),
          offer: get('offer'),
          alternative: get('alternative'),
          revenue: num('revenue'),
          profit: num('profit'),
          ticket: num('ticket'),
          unit: num('unit'),
          risk: num('risk'),
          budget: num('budget'),
          duration: num('duration'),
          contact: num('contact'),
          convert: num('convert'),
        };
        if (op === 'launch') {
          const count = num('count'),
            city = get('city'),
            complement = get('complement');
          if (![10, 50, 100].includes(count) || [city, complement].some((x) => x.length < 2 || x.length > 60))
            return 'invalid';
          spec.launch = { city, count, complement };
          spec.revenue = count * spec.ticket;
          spec.profit = Math.max(0, count * (spec.unit - spec.risk) - spec.budget);
        }
        if (
          !targets(spec) ||
          [spec.audience, spec.offer, spec.alternative].some((x) => x.length < 3 || x.length > 240) ||
          spec.offer === spec.alternative ||
          spec.anchor.length > 80
        )
          return 'invalid';
        await db.query(
          'update public.acquisition_plans set tracking=true,revision=revision+1 where closed is null and not tracking and ends<$1::date',
          [day],
        );
        const added = await db.query(
          'insert into public.acquisition_plans(ends,spec) values($1::date+($2::int-1),$3) on conflict do nothing',
          [day, spec.duration, spec],
        );
        return added.rowCount ? 'started' : 'stale';
      }
      if (!plan || get('id') !== plan.id || num('revision') !== plan.revision) return 'stale';
      if (op === 'metrics') {
        const reach = !get('reach') ? null : integer(get('reach'), 1e9),
          spent = integer(get('spent'));
        if ((get('reach') && reach == null) || spent == null) return 'invalid';
        await db.query(
          'update public.acquisition_plans set reach=$1,spent=$2,revision=revision+1 where id=$3',
          [reach, spent, plan.id],
        );
        return 'saved';
      }
      const { queue, facts } = await progress(db, plan.id);
      if (op === 'answer') {
        const person = queue.find((x) => x.id === get('person') && x.inquiry === get('inquiry'));
        if (!person) return 'stale';
        await db.query(
          'insert into public.acquisition_replies(plan_id,customer_id) values($1,$2) on conflict do nothing',
          [plan.id, person.id],
        );
        await db.query('select public.update_inquiry($1,null,true)', [person.inquiry]);
        return 'answered';
      }
      const decision = get('decision'),
        comment = get('comment');
      if (
        op !== 'finish' ||
        !['adapt', 'stop', 'repeat'].includes(decision) ||
        comment.length < 3 ||
        comment.length > 240 ||
        (decision !== 'stop' && (!plan.ready || plan.spent == null))
      )
        return 'invalid';
      const cap = await capacityFor(db, day, await storeGoal(db, day));
      const report = coach(plan.spec, facts, plan.days, plan.reach, plan.spent, cap);
      const result = compare(facts.a, facts.b, plan.ready);
      if (
        decision === 'repeat' &&
        (cap.covered ||
          cap.hold ||
          !facts.matched ||
          report.sourceNet == null ||
          report.sourceNet <= 0 ||
          report.net == null ||
          report.net <= 0 ||
          (plan.spent ?? 0) > plan.spec.budget)
      )
        return 'invalid';
      const review = {
        ...facts,
        sourceNet: report.sourceNet,
        ready: plan.ready,
        spent: plan.spent,
        measureDays: plan.windowDays,
        achieved: report.achieved,
        buyerGap: report.buyerGap,
        revenueGap: report.revenueGap,
        profitGap: report.profitGap,
        net: report.net,
        result,
        comment,
      };
      await db.query(
        'update public.acquisition_plans set closed=now(),decision=$1,review=$2,revision=revision+1 where id=$3',
        [decision, review, plan.id],
      );
      return 'closed';
    });
    revalidatePath('/');
    revalidatePath('/value');
    revalidatePath(path);
    revalidatePath('/growth');
    revalidatePath('/acquisition/hub');
    revalidatePath('/inquiries');
    revalidatePath('/acquisition');
    if (op === 'launch' && outcome === 'started') redirect('/acquisition/hub#launch');
    redirect(
      path +
        '?result=' +
        outcome +
        (['saved', 'answered'].includes(outcome) ? '&plan=' + get('id') : '') +
        (outcome === 'answered' ? '#responses' : ''),
    );
  });
}
