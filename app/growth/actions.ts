'use server';
import { registerGroups, checkGroups } from '@/modules/coaching/cohorts';
import { strategies } from '@/lib/growth-adaptation';
import { componentReview } from '@/lib/growth-components';
import { promiseFor, costConflict, totals, resourceLedger } from '@/lib/growth-outcome';
import { initiatives } from '@/lib/growth-board';
import { practiceResults, managerCycle, substantialProof } from '@/lib/growth-cycle';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { markWeek } from '@/lib/growth-strategy';
import { businessToday } from '@/lib/as-of';
import { tracks, barriers, sectors, periods, decisions, plusDays, readFields } from '@/lib/coaching.mjs';
import { counters, metrics } from '@/lib/growth-guidance';
import { remember, memoryOf } from '@/lib/growth-memory';
import { parseLimits } from '@/lib/growth-dialog';
import type { Past } from '@/modules/coaching';
import { stamp, work } from '@/lib/growth-target';
import { schedulePairs, designs, type ProofLog } from '@/lib/growth-impact';
import { evidenceOfAction } from '@/modules/coaching';
import { randomInt, randomUUID } from 'node:crypto';
import { planCampaigns } from '@/modules/coaching/events';
import { analyticsAsOf } from '@/lib/as-of';
import { checkDays, followupDate, followupOutcomes } from '@/lib/growth-review';
import {
  dayResult,
  evidence,
  readJournal,
  growthContext,
  observation,
  reviewWindow,
} from '@/modules/coaching';
import { claimsFor } from '@/modules/support';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';

export async function saveGrowth(form: FormData) {
  return guarded(async () => {
    const { text, integer, key } = readFields(form);
    const op = key('op', {
      profile: 1,
      todayLimits: 1,
      zeroWeek: 1,
      scenario: 1,
      portfolio: 1,
      resetWork: 1,
      verifyMethod: 1,
      path: 1,
      finishPath: 1,
      session: 1,
      dayAction: 1,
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
      await withTenant(c, (db) =>
        db.query('SELECT public.growth_team($1,$2)', [uuid('id'), op === 'approve']),
      );
    } else {
      if (c.seller_role !== (op === 'reply' ? 'support' : 'owner'))
        throw new Error('اجازه این کار را ندارید.');
      const store = uuid('store');
      if (op !== 'reply' && store !== c.seller_id)
        throw new Error('فروشگاه تغییر کرده است. صفحه را تازه کن.');
      await withTenant(op === 'reply' ? claimsFor(c, store) : c, async (db) => {
        let data: object;
        let revision = op === 'reply' ? 0 : integer('revision', 0, 2147483647);
        const j = !['ask', 'revoke', 'reply'].includes(op)
          ? await readJournal(
              db,
              !['start', 'portfolio', 'scenario', 'dayAction', 'review', 'resetWork'].includes(op),
              !['review', 'resetWork'].includes(op),
            )
          : null;
        const active = j?.active;
        if (j && j.revision !== revision) throw new Error('برنامه تغییر کرده است. صفحه را تازه کن.');
        switch (op) {
          case 'path': {
            if (!j || j.profile.path || active) throw new Error('ابتدا برنامه باز را مرور کن.');
            const metric = key('metric', metrics);
            const start = businessToday();
            const t = await observation(db, metric, plusDays(start, -1));
            data = {
              ...j.profile,
              path: {
                id: randomUUID(),
                title: text('title', 160, 3),
                start,
                due: plusDays(start, 89),
                metric,
                threshold: integer('threshold', 1, 1e14),
                initial: t.reliable && t.asOf === plusDays(start, -1) ? t.amount : null,
              },
            };
            break;
          }
          case 'finishPath': {
            if (!j?.profile.path || active?.path?.id === j.profile.path.id)
              throw new Error('ابتدا اقدام متصل به مسیر را مرور کن.');
            const { path, ...rest } = j.profile;
            const observed = await observation(db, path.metric, path.due);
            const final =
              observed.reliable && observed.asOf >= plusDays(path.start, 6) ? observed.amount : null;
            data = {
              ...rest,
              previousPaths: [
                { ...path, closed: businessToday(), lesson: text('lesson', 300, 3), final },
                ...(rest.previousPaths ?? []),
              ].slice(0, 12),
            };
            break;
          }
          case 'verifyMethod': {
            const day = businessToday(),
              x = active?.experiment;
            if (
              !j ||
              !active?.since ||
              !x ||
              !x.design ||
              day !== text('day') ||
              day < x.start ||
              day > plusDays(x.start, 27) ||
              x.log?.[day]
            )
              throw new Error('ثبت امروز مجاز نیست یا قبلاً انجام شده است.');
            const days: ProofLog = { ...x.log, [day]: key('followed', { yes: 1, no: 1 }) as 'yes' | 'no' };
            data = { ...j.profile, calendarLog: { since: active.since, days } };
            break;
          }
          case 'resetWork': {
            if (!j || text('confirm') !== 'yes') throw new Error('بازبینی روش را تأیید کن.');
            const memory = { ...memoryOf(j) };
            delete memory[key('channel', work) as keyof typeof work];
            data = { ...j.profile, memory };
            break;
          }
          case 'zeroWeek': {
            const date = businessToday(),
              start = text('start');
            if (!j || date !== text('date') || date !== analyticsAsOf())
              throw new Error('تاریخ تحلیل تغییر کرده است.');
            if (text('reason') === 'reset') {
              data = { ...j.profile, zeroWeeks: undefined };
              break;
            }
            const zeroWeeks = markWeek(j.profile.zeroWeeks, date, start, text('reason'));
            const existing = await db.query(
              "SELECT 1 FROM public.v_valid_invoices WHERE status='completed' AND seller_id=app.current_seller_id() AND purchased_at>=app.day_start($1::date) AND purchased_at<app.day_start($1::date+7) LIMIT 1",
              [start],
            );
            if (existing.rowCount && text('reason') !== 'clear')
              throw new Error('فاکتور ثبت شده است. صفحه را تازه کن.');
            data = { ...j.profile, zeroWeeks };
            break;
          }
          case 'todayLimits': {
            const date = businessToday();
            if (!j || text('date') !== date) throw new Error('روز تغییر کرد. صفحه را تازه کن.');
            const value = {
              minutes: text('availableTime') ? integer('availableTime', 0, 1440) : undefined,
              budget: text('availableMoney') ? integer('availableMoney', 0, 1e13) : undefined,
              smsOnly: text('smsPolicy') === 'only',
              noSms: text('smsPolicy') === 'deny',
              contacts: text('noCalls') === 'yes',
              addons: text('noAddons') === 'yes',
            };
            data = { ...j.profile, todayLimits: text('clear') === 'yes' ? undefined : { date, value } };
            break;
          }
          case 'scenario': {
            if (!j || active || text('date') !== businessToday())
              throw new Error('وضعیت دوره تغییر کرده است. صفحه را تازه کن.');
            const category = key('category', initiatives) as keyof typeof initiatives;
            const date = businessToday();
            const items = { ...(j.profile.scenarios?.date === date ? j.profile.scenarios.items : {}) };
            if (text('remove') === 'yes') delete items[category];
            else {
              const gross = integer('gross', 1, 1e13);
              items[category] = {
                title: text('description', 70, 4),
                minutes: integer('minutes', 1, 1440),
                cash: integer('cash', 0, 1e13),
                capital: integer('capital', 0, 1e13),
                sales: integer('sales', 0, 1e13),
                gross,
                down: integer('down', 0, gross),
                separate: text('separate') === 'yes',
              };
            }
            data = { ...j.profile, scenarios: { date, items } };
            break;
          }
          case 'portfolio': {
            if (!j || active) throw new Error('اول برنامه فعال را مرور کن.');
            const context = await growthContext(db, j),
              board = context.board;
            if (
              !board ||
              board.reason ||
              !board.best.rows.length ||
              board.date !== businessToday() ||
              text('stamp') !== board.stamp
            )
              throw new Error('پیشنهاد یا منابع تغییر کرد. دوباره بررسی کن.');
            const choice = board.best,
              focus = choice.rows[0].focus;
            const skill = managerCycle(j, focus, board.date);
            const metric = board.policy.gap ? 'goods' : 'weeklyProfit';
            const initial = await observation(db, metric, plusDays(board.date, -1));
            const forecastRecord = promiseFor(
              context.day!.pace,
              choice,
              board.policy.gap,
              board.policy.profitGap,
            );
            const threshold =
              (metric === 'goods' ? forecastRecord.baseSales : forecastRecord.baseProfit) ?? initial.amount;
            if (!initial.reliable || threshold == null)
              throw new Error('مبنای هفته شروع قابل تأیید نیست. ثبت فروش و بهای خرید را بررسی کن.');
            const pathId = text('portfolioPath');
            const linked = pathId ? j.profile.path : undefined;
            if (
              pathId &&
              (!linked ||
                linked.id !== pathId ||
                linked.start > board.date ||
                linked.due < plusDays(board.date, 6))
            )
              throw new Error('مسیر انتخابی تمام هفته را پوشش نمی‌دهد. مسیر را بازبینی کن.');
            data = {
              path: linked,
              portfolio: choice,
              forecastRecord,
              groups: await registerGroups(
                db,
                form,
                choice.rows.filter((r) => r.source === 'owner').map((r) => r.key),
                board.date,
              ),
              minuteValue: board.policy.value,
              practice: { key: skill.key, task: skill.task },
              period: 'week',
              due: plusDays(board.date, 6),
              focus,
              initial,
              metric,
              threshold: threshold + (metric === 'goods' ? choice.sales : choice.net),
              since: (await db.query('SELECT clock_timestamp()::text AS since')).rows[0].since,
              baseline: context.snapshot,
              action: ('اجرای برنامه هفتگی · ' + choice.rows.map((r) => r.title).join('، ')).slice(0, 175),
              target: choice.rows.length,
              unit: 'اقدام کامل',
              responsible: text('responsible', 60, 2),
              confidence: integer('confidence', 1, 10),
              reality: text('reality', 300, 3),
              trigger: text('trigger', 180, 3),
              fallback: text('fallback', 240, 3),
              expect:
                'بررسی تغییر عملکرد هفتگی با احتساب زمان، هزینه و سرمایه. ثبت برنامه به معنی اجرای آن نیست.',
            };
            break;
          }
          case 'profile': {
            const constraint = text('constraint', 300);
            const parsed = parseLimits(constraint);
            if (parsed.question) throw new Error(parsed.question);
            const noteLimits =
              constraint === j?.profile.constraint && j.profile.noteLimits && !/تا ساعت/.test(constraint)
                ? j.profile.noteLimits
                : parsed.question || !Object.keys(parsed.value).length
                  ? undefined
                  : {
                      date: /امروز|تا ساعت/.test(constraint) ? businessToday() : undefined,
                      value: parsed.value,
                    };
            data = {
              ...j?.profile,
              noteLimits,
              contactFloor: text('contactFloor')
                ? integer('contactFloor', 0, 100)
                : (j?.profile.contactFloor ?? 5),
              addonFloor: text('addonFloor') ? integer('addonFloor', 0, 100) : (j?.profile.addonFloor ?? 5),
              minGain: text('minGain') ? integer('minGain', 0, 1e13) : 0,
              minuteValue: text('minuteValue') ? integer('minuteValue', 0, 1e9) : 0,
              flex: text('flex') ? integer('flex', 0, 5) : (j?.profile.flex ?? 2),
              dailyCash: text('dailyCash') ? integer('dailyCash', 0, 1e13) : 0,
              purchaseCash: text('purchaseCash') ? integer('purchaseCash', 0, 1e13) : 0,
              minMargin: text('minMargin') ? integer('minMargin', 0, 100) : 0,
              contactMinutes: text('contactMinutes') ? integer('contactMinutes', 1, 1440) : 2,
              addonMinutes: text('addonMinutes') ? integer('addonMinutes', 1, 1440) : 1,
              contactCost: text('contactCost') ? integer('contactCost', 0, 1e12) : 0,
              addonCost: text('addonCost') ? integer('addonCost', 0, 1e12) : 0,
              minutes: integer('minutes', 1, 1440),
              team: integer('team', 1, 100000),
              sector: key('sector', sectors),
              budget: text('budget') ? integer('budget', 0, 1e14) : null,
              vision: text('vision', 300),
              constraint,
              skills: Object.fromEntries(Object.keys(tracks).map((k) => [k, integer('skill_' + k, 0, 3)])),
            };
            break;
          }
          case 'dayAction': {
            if (!j || active) throw new Error('اول برنامه فعال را مرور کن.');
            const context = await growthContext(db, j);
            const day = context.day;
            const line = day?.lines.find((v) => v.key === key('counter', work));
            if (
              !day ||
              !line ||
              day.pace.date !== businessToday() ||
              text('stamp', 1024) !== stamp(day, line)
            )
              throw new Error('وضعیت فروش یا ظرفیت تغییر کرد. پیشنهاد امروز را دوباره بررسی کن.');
            const item = work[line.key];
            const bundle = text('bundle') === 'yes' ? day.lines : undefined;
            if (bundle && (bundle.length !== 2 || bundle[0].key !== line.key))
              throw new Error('برنامه ترکیبی تغییر کرده است.');
            const tactic = bundle ? 'اجرای ترکیبی تماس و پیشنهاد مکمل' : item.tactic;
            const since = (await db.query('SELECT clock_timestamp()::text AS since')).rows[0].since;
            const path = text('linkPath') === 'yes' ? j.profile.path : undefined;
            if (path && path.due < day.pace.date) throw new Error('موعد مسیر گذشته است.');
            const skill = managerCycle(j, item.focus, businessToday());
            data = {
              practice: { key: skill.key, task: skill.task },
              period: 'day',
              forecastRecord: promiseFor(day.pace, bundle ?? [line]),
              minuteValue: day.limits.minuteValue,
              due: day.pace.date,
              focus: item.focus,
              counter: line.key,
              since,
              path,
              evidence: context.findings[0].value,
              assignment: line,
              bundle,
              origin: context.roots.find((v) => v.focus === item.focus && v.strength > 0),
              action: tactic,
              tactic,
              target: bundle ? bundle[0].count + bundle[1].count : line.count,
              unit: bundle ? 'مورد' : item.unit,
              responsible: text('responsible', 60, 2),
              confidence: integer('confidence', 1, 10),
              reality: text('reality', 300, 3),
              trigger: text('trigger', 180, 3),
              fallback: text('fallback', 240, 3),
              expect: text('expect', 180, 3),
              baseline: context.snapshot,
            };
            break;
          }
          case 'start': {
            const period = key('period', periods);
            const focus = key('focus', tracks);
            const metric = text('metric') ? key('metric', metrics) : undefined;
            const counter = text('counter') ? key('counter', counters) : undefined;
            if (counter && counters[counter][0] !== focus)
              throw new Error('شیوه شمارش با حوزه برنامه سازگار نیست.');
            if (!j) throw new Error('دفتر رشد در دسترس نیست.');
            const context = await growthContext(db, j);
            const origin = context.roots.find((r) => r.id === text('rootId', 40) && r.focus === focus);
            let experiment;
            if (text('experiment') === 'yes') {
              if (
                period !== 'month' ||
                !['contacts', 'addons', 'followup'].includes(counter ?? '') ||
                analyticsAsOf() !== businessToday() ||
                !text('tactic', 180).trim()
              )
                throw new Error('برای سنجش، روش مشخص و اقدام قابل شمارش در برنامه ۳۰ روزه لازم است.');
              const rate = j.profile.minuteValue ?? 0;
              const oldTime = rate ? integer('normalMinutes', 0, 1440) : 0;
              const freshTime = rate && text('freshMinutes') ? integer('freshMinutes', 0, 1440) : oldTime;
              const direct = integer('unitExpense', 0, 1e9);
              experiment = schedulePairs(businessToday(), () => randomInt(2) === 1, direct + rate * oldTime);
              const design = text('design') ? (key('design', designs) as keyof typeof designs) : 'volume';
              experiment = {
                ...experiment,
                design,
                newCost: (text('newCost') ? integer('newCost', 0, 1e9) : direct) + rate * freshTime,
                setup: text('setupCost') ? integer('setupCost', 0, 1e13) : 0,
              };
            }
            const causes = Array.from({ length: 5 }, (_, i) => text('why' + i, 150)).filter(Boolean);
            const start = businessToday(),
              due = plusDays(start, periods[period][1] - 1);
            const path = text('linkPath') === 'yes' ? j.profile.path : undefined;
            if (text('linkPath') === 'yes' && (!path || path.due < due))
              throw new Error('پایان اقدام باید تا پایان مسیر باشد.');
            const initial = metric ? await observation(db, metric, plusDays(start, -1)) : undefined;
            const since = (await db.query('SELECT clock_timestamp()::text AS since')).rows[0].since;
            const skill = managerCycle(j, focus, businessToday());
            data = {
              practice: { key: skill.key, task: skill.task },
              minuteValue: j.profile.minuteValue ?? 0,
              period,
              due,
              initial,
              origin,
              experiment,
              path,
              test: text('test', 220),
              risk: text('risk', 180),
              focus,
              metric,
              threshold: metric ? integer('threshold', 1, 1e14) : undefined,
              evidence: context.findings.find((f) => f.focus === focus)?.value,
              causes,
              hypothesis: text('hypothesis', 200),
              disproof: text('disproof', 200),
              counter,
              tactic: counter ? text('tactic', 180) : undefined,
              since,
              action: counter ? counters[counter][1] : text('action', 180, 3),
              target: integer('target', 1, 10000),
              unit: counter ? counters[counter][2] : text('unit', 30, 1),
              responsible: text('responsible', 60, 2),
              confidence: integer('confidence', 1, 10),
              reality: text('reality', 300, 3),
              trigger: text('trigger', 180, 3),
              fallback: text('fallback', 240, 3),
              expect: text('expect', 180, 3),
              baseline: context.snapshot,
            };
            break;
          }
          case 'session':
            if (!active) throw new Error('برای جلسه پیگیری یک برنامه فعال لازم است.');
            data = {
              done: active.done,
              barrier: key('barrier', barriers),
              note: text('next', 240, 3),
              session: {
                date: businessToday(),
                previous: active.checks.some((c) => c.session)
                  ? key('previous', followupOutcomes)
                  : undefined,
                due: text('checkDate')
                  ? followupDate(businessToday(), active.due, key('checkDate', checkDays))
                  : undefined,
                obstacle: key('barrier', barriers),
                strategy: text('strategy') ? key('strategy', strategies) : 'manual',
                exception: text('exception', 240, 3),
                next: text('next', 240, 3),
                confidence: integer('confidence', 1, 10),
              },
            };
            break;
          case 'check':
            data = {
              done: active?.events != null ? active.done : integer('done', 0, 10000),
              barrier: key('barrier', barriers),
              note: text('note', 300),
            };
            break;
          case 'review': {
            if (!active) throw new Error('برنامه فعال نیست.');
            const practiceResult =
              active.practice && text('practiceResult') ? key('practiceResult', practiceResults) : undefined;
            if (practiceResult === 'applied' && !substantialProof(text('practiceProof', 200)))
              throw new Error(
                'اقدام و نتیجه قابل مشاهده را در چند کلمه بنویس. اگر اجرا کامل نیست، گزینه بخشی انجام شد را انتخاب کن.',
              );
            const campaign = text('campaign')
              ? (await planCampaigns(db, active, analyticsAsOf(), uuid('campaign')))[0]
              : undefined;
            if (text('campaign') && !campaign) throw new Error('کمپین انتخابی در بازه این برنامه نیست.');
            const shared = !!active.portfolio || !!active.assignment;
            const number = (field: string, max: number) => (text(field) ? integer(field, 0, max) : undefined);
            const lastCost = number('extraCost', 1e14),
              lastTime = number('actualMinutes', 1000000);
            const direct = totals(number('periodCost', 1e14), lastCost, shared);
            const elapsed = totals(number('periodMinutes', 1000000), lastTime, shared);
            const extraCost = shared ? direct : lastCost,
              actualMinutes = shared ? elapsed : lastTime;
            const resourceDays = active.portfolio
              ? resourceLedger(
                  [
                    ...new Set([
                      ...Array.from({ length: 7 }, (_, i) => plusDays(active.started, i)),
                      businessToday(),
                    ]),
                  ]
                    .filter((day) => day <= businessToday())
                    .filter((day) => text('cash_' + day) || text('minutes_' + day))
                    .map((day) => ({
                      day,
                      cash: integer('cash_' + day, 0, 1e14),
                      minutes: integer('minutes_' + day, 0, 1000000),
                    })),
                  active.started,
                  businessToday(),
                  extraCost,
                  actualMinutes,
                )
              : undefined;
            const totalCost =
              direct != null && (!active.minuteValue || elapsed != null)
                ? direct + (elapsed ?? 0) * (active.minuteValue ?? 0)
                : undefined;
            const components = componentReview(active, form, [businessToday(), analyticsAsOf()].sort()[0]);
            await checkGroups(db, active, components, [businessToday(), analyticsAsOf()].sort()[0]);
            if (costConflict({ extraCost, actualMinutes, components }))
              throw new Error(
                'مجموع هزینه یا زمان اجزا از کل بیشتر است. مبلغ و دقیقه کل باید شامل همه اجزا باشد.',
              );
            if (active.portfolio) {
              const done = components.filter((c) => c.complete).length;
              if (done < active.done && text('correctDone') !== 'yes')
                throw new Error('موارد کامل را مشخص کن یا کاهش تعداد ثبت‌شده را تأیید کن.');
              if (done !== active.done)
                await db.query("SELECT public.growth_write('check',$1,$2::jsonb)", [
                  revision++,
                  { automatic: true, done, barrier: 'none', note: 'شمارش موارد تأییدشده در مرور مدیر' },
                ]);
              active.done = done;
            }
            // The stored count can lag live events. Freeze the final observation and close atomically.
            if (active?.events != null && active.checks[0]?.done !== active.done) {
              await db.query("SELECT public.growth_write('check',$1,$2::jsonb)", [
                revision++,
                { automatic: true, done: active.done, barrier: 'none', note: 'شمارش خودکار پایان دوره' },
              ]);
            }
            data = {
              ...(await evidenceOfAction(
                db,
                active,
                totalCost,
                !!text('disrupted', 200),
                text('adhered') === 'yes',
              )),
              revisedCause: active.origin
                ? (await growthContext(db, j!)).roots.find((v) => v.id === active.origin?.id)
                : undefined,
              components: components.length ? components : undefined,
              practiceResult,
              practiceProof: text('practiceProof', 200),
              nextPractice: text('nextPractice', 200),
              methodDays: active.experiment?.log,
              decisions: active.bundle
                ? Object.fromEntries(
                    active.bundle.map((l) => [
                      l.key,
                      text('decision_' + l.key)
                        ? key('decision_' + l.key, decisions)
                        : key('decision', decisions),
                    ]),
                  )
                : undefined,
              adhered: active.experiment ? text('adhered') === 'yes' : undefined,
              progress: active.progress,
              finalDay: await dayResult(db, active),
              campaign,
              observation: await reviewWindow(db, active),
              actualMinutes,
              extraCost,
              resourceDays,
              disrupted: text('disrupted', 200),
              reflection: text('reflection', 300),
              events: active?.events,
              outcome: key('outcome', { met: 1, partial: 1, miss: 1, unknown: 1 }),
              lesson: text('lesson', 500, 3),
              decision: key('decision', decisions),
              result: (await evidence(db)).snapshot,
            };
            break;
          }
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
        const operation = ['dayAction', 'portfolio'].includes(op)
          ? 'start'
          : op === 'session'
            ? 'check'
            : [
                  'path',
                  'finishPath',
                  'resetWork',
                  'zeroWeek',
                  'todayLimits',
                  'verifyMethod',
                  'scenario',
                ].includes(op)
              ? 'profile'
              : op;
        await db.query('SELECT public.growth_write($1,$2,$3::jsonb)', [operation, revision, data]);
        if (op === 'review' && j && active) {
          const memory = remember(memoryOf(j), {
            ...active,
            closed: businessToday(),
            review: data as Past['review'],
          });
          await db.query("SELECT public.growth_write('profile',$1,$2::jsonb)", [
            revision + 1,
            { ...j.profile, memory, calendarLog: undefined },
          ]);
        }
      });
    }
    for (const p of ['/', '/growth', '/assistant', '/support', '/kimia-team']) revalidatePath(p);
    redirect(route + '?done=' + op + (op === 'ask' || op === 'revoke' ? '#human' : ''));
  });
}
