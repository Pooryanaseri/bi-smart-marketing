import { pilotHistory } from '../../lib/growth-pilot.ts';
import { reserve, debits } from '../../lib/growth-outcome.ts';
import { quality, refusal } from '../../lib/growth-quality.ts';
import { createHash } from 'node:crypto';
import type { PoolClient } from 'pg';
import type { Journal } from './index';
import { weekNeed } from '../../lib/growth-target.ts';
import type { TargetPlan, Work } from '../../lib/growth-target';
import { compareActions, ownerOptions, dailyOption } from '../../lib/growth-board.ts';
import { getDecisionInputs } from '@/modules/goals/decision-review';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import { getGoalRestock } from '@/modules/goals/restock';
import { businessToday } from '@/lib/as-of';

export async function actionBoard(db: PoolClient, j: Journal, day: TargetPlan | null, blocked: Work[]) {
  if (!day) return null;
  const { pace: p, limits: l } = day,
    date = p.date;
  const locked =
    day.guard ||
    (date !== businessToday()
      ? 'تاریخ فروش به‌روز نیست.'
      : j.active
        ? 'ابتدا تعهد باز را مرور کن.'
        : p.days < 7
          ? 'کمتر از هفت روز تا پایان هدف مانده است.'
          : p.uncertain ||
              (p.sales?.remaining && (!p.forecast?.sales || p.forecast.sales.weak)) ||
              (p.profit?.remaining && (!p.forecast?.profit || p.forecast.profit.weak))
            ? 'برآورد نامطمئن است. سناریوها فقط برای بررسی‌اند.'
            : '');
  const manual = j.profile.scenarios?.date === date ? j.profile.scenarios.items : {};
  const options = ownerOptions(manual);
  const usage = reserve(j, date);
  const charged = debits(
    l.reserved ? undefined : usage,
    day.spent - day.lines.reduce((a, x) => a + x.cost, 0),
    day.used - day.lines.reduce((a, x) => a + x.minutes, 0),
  );
  const cash = Math.max(0, l.budget - charged.cash),
    minutes = Math.max(0, l.minutes - charged.minutes),
    capital = Math.max(0, (j.profile.purchaseCash ?? 0) - usage.capital);
  // Compare incremental coverage over seven days. Only today's extra work
  // is charged. Do not multiply a day action or a monthly lever by seven.
  const gap = p.sales ? weekNeed(p.sales, p.today, p.days, p.forecast?.sales).gap : 0,
    profitGap = p.profit ? weekNeed(p.profit, p.todayProfit, p.days, p.forecast?.profit).gap : 0;
  const daily = dailyOption(day);
  if (daily) options.push(daily);
  const excluded: string[] = [];
  if (l.unavailable?.includes('contacts')) excluded.push('followup', 'retention');
  if (l.noSms || (!l.smsOnly && l.unavailable?.includes('contacts'))) excluded.push('sms');
  if (l.smsOnly) excluded.push(...options.map((o) => o.key), 'buy');
  if (blocked.includes('contacts')) excluded.push('retention');
  if (l.unavailable?.includes('addons') || blocked.includes('addons')) excluded.push('basket');
  if ((j.profile.team ?? 1) < 2) excluded.push('training');
  let sourceIds: string[] = [];
  if (!locked && (gap || profitGap)) {
    if (!excluded.includes('sms') && minutes >= 2) {
      const inputs = await getDecisionInputs(db, Math.max(1, gap), cash, l.minMargin);
      if (inputs.messagingEnabled) {
        const selection = choosePortfolio(inputs.offers, {
          gap: Math.max(1, gap),
          capacity: Math.floor(minutes / 2),
          budget: inputs.budget,
          minMargin: l.minMargin,
        });
        if (selection.ids.length) {
          sourceIds = selection.ids;
          const gross = selection.profit + selection.cost;
          options.push({
            key: 'sms',
            focus: 'market',
            source: 'messages',
            title: 'پیام هدفمند برای ' + selection.ids.length.toLocaleString('fa-IR') + ' مخاطب مجاز',
            href: '/goal/decisions',
            minutes: selection.ids.length * 2,
            cash: Math.ceil(selection.cost),
            capital: 0,
            sales: Math.floor(selection.revenue),
            gross: Math.floor(gross),
            down: Math.floor(gross * 0.7),
            separate: false,
          });
        }
      }
    }
    if (!l.smsOnly && capital && minutes >= 10) {
      const stock = (await getGoalRestock(db, date, capital, Math.max(1, gap), 6)).basket;
      if (stock) {
        sourceIds.push(...stock.items.map((i) => i.id + '-' + i.units));
        options.push({
          key: 'buy',
          title: 'تأمین ' + stock.items.length.toLocaleString('fa-IR') + ' قلم در افق هفته',
          source: 'stock',
          focus: 'stock',
          href: '/goal/decisions',
          minutes: 10,
          cash: 0,
          capital: Math.ceil(stock.cost),
          sales: Math.floor(stock.revenue),
          gross: Math.floor(stock.gross),
          down: Math.floor(stock.downside.gross),
          separate: false,
        });
      }
    }
  }
  const report = quality(j, date);
  const pilots = pilotHistory(j, date);
  for (const o of options) o.refusal = pilots.refusal(o) || refusal(report, o);
  const reason = locked || (!gap && !profitGap ? 'با روند فعلی کسری هفتگی برآورد نمی‌شود.' : '');
  const result = compareActions(options, {
    cash,
    minutes,
    capital,
    value: l.minuteValue,
    margin: l.minMargin,
    gap,
    profitGap,
    flex: l.flex,
    floor: l.minGain,
    forbidden: [...report.combos],
    blocked: reason ? options.map((o) => o.key) : excluded,
  });
  const stamp = createHash('sha256')
    .update(JSON.stringify([date, j.revision, p, sourceIds, result]))
    .digest('hex');
  return { ...result, reason, stamp, manual, date };
}
