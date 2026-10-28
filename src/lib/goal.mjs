// «هدف سود این ماه» (0140): the month's goal in plain words, and today's steps toward it ranked by the profit each can
// add. Pure (tested in tests/goal.test.mjs): the numbers come from public.goal_status; nothing here invents one.
import { toman } from './explain.mjs';

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const pctFmt = (v) => `${intFmt.format(Math.round(v * 100))}٪`;
export const MONTHS_FA = ['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر', 'آبان', 'آذر', 'دی', 'بهمن', 'اسفند'];

/** Where the month stands: one line, a tone, and the end-of-month projection (only once a few days are in). */
export function goalVerdict(s) {
  if (!s.goal) return null;
  const target = Number(s.goal.target), sofar = Number(s.profit_so_far), pace = Number(s.pace);
  const pct = target > 0 ? Math.min(100, Math.max(0, Math.round((sofar / target) * 100))) : 0;
  const early = s.days_elapsed < 5;
  const projection = early ? null : Number(s.projection);
  if (s.state === 'reached') {
    return { tone: 'good', pct, projection, headline: `هدف این ماه رسید: ${toman(sofar)} سود خالص از ${toman(target)}. 👏`,
      detail: 'هر سودی از اینجا بیشتر از هدف است.' };
  }
  if (s.state === 'ahead') {
    return { tone: 'good', pct, projection, headline: `جلوتر از برنامه‌اید: ${toman(sofar)} سود تا امروز؛ برنامه تا امروز ${toman(pace)} بود.`,
      detail: s.days_left > 0 ? `برای رسیدن به هدف، روزی ${toman(s.per_day_needed)} سود در ${intFmt.format(s.days_left)} روز باقی کافی است.` : '' };
  }
  return { tone: 'warn', pct, projection, headline: `${toman(pace - sofar)} عقب‌تر از برنامه‌اید: ${toman(sofar)} سود تا امروز؛ برنامه تا امروز ${toman(pace)} بود.`,
    detail: s.days_left > 0 ? `از فردا روزی ${toman(s.per_day_needed)} سود لازم است (${intFmt.format(s.days_left)} روز مانده). قدم‌های زیر به ترتیب سودشان است.`
      : 'ماه تمام شد؛ ببینید کدام قدم کمتر برداشته شد.' };
}

const BASIS = { measured: 'سنجیده با گروه کنترل', observed: 'از نتیجه کارهای قبلی شما (بدون گروه کنترل)', assumed: 'فرض محتاطانه تا داده کافی جمع شود' };
export const basisText = (b) => BASIS[b] ?? '';

/**
 * Today's steps: one per lever that can add profit, ranked by the profit it adds in a month, with where to do it
 * and why the number is what it is (GR-09). Dead stock is cash to free, listed last and never counted as profit.
 * @param {any} p  the proposal (goal_status.proposal)  @param {{ callsToday?: number }} o
 */
export function goalSteps(p, { callsToday } = {}) {
  const steps = [];
  for (const l of p.levers ?? []) {
    const monthly = Number(l.monthly);
    if (!(monthly > 0)) continue;
    if (l.key === 'calls') {
      const n = callsToday ?? Math.min(5, l.people);
      if (!n) continue;
      steps.push({ key: 'calls', monthly, href: '/#calls-h', title: `امروز با ${intFmt.format(n)} مشتری همیشگی که دیر کرده تماس بگیرید`,
        why: `${intFmt.format(l.people)} مشتری همیشگی از موعد خریدشان گذشته‌اند. ${l.basis === 'observed'
          ? `از تماس‌های قبلی، ${pctFmt(l.rate)} ظرف ۱۴ روز خرید کردند، هر کدام با ${toman(l.per_buyer)} سود.`
          : `فرض محتاطانه: ${pctFmt(l.rate)} دوباره بخرند، با سود معمول هر فاکتور (${toman(l.per_buyer)}).`}`, basis: l.basis });
    } else if (l.key === 'winback') {
      steps.push({ key: 'winback', monthly, href: '/#money-h', title: `پیام بازگشت به ${intFmt.format(l.people)} مشتری که در حال رفتن‌اند`,
        why: l.basis === 'measured'
          ? `پیام‌های بازگشت قبلی شما، در مقایسه با گروه کنترل، به ازای هر نفر ${toman(l.per_person)} سود اضافه آوردند (${intFmt.format(l.treated)} نفر).`
          : `فرض محتاطانه: ${pctFmt(l.rate)} برگردند، با سود معمول هر فاکتور (${toman(l.per_order)}). پیام فقط با تأیید شما فرستاده می‌شود.`, basis: l.basis });
    } else if (l.key === 'till') {
      steps.push({ key: 'till', monthly, href: '/sell', title: 'سر صندوق، کالای مکمل را پیشنهاد بدهید (بدون تخفیف)',
        why: `${pctFmt(l.share)} فاکتورها کالایی دارند که کالای مکملش شناخته شده است؛ ${l.basis === 'observed'
          ? `تا امروز ${pctFmt(l.acceptance)} پیشنهادها پذیرفته شد`
          : `فرض محتاطانه: ${pctFmt(l.acceptance)} بپذیرند`}، هر کدام با حدود ${toman(l.unit_profit)} سود.`, basis: l.basis });
    }
  }
  steps.sort((a, b) => b.monthly - a.monthly);
  if (p.dead_stock?.products > 0 && Number(p.dead_stock.cash) > 0) {
    steps.push({ key: 'dead', monthly: 0, href: '/pricing', title: `${intFmt.format(p.dead_stock.products)} کالای راکد را به پول برگردانید`,
      why: `${toman(p.dead_stock.cash)} (به قیمت خرید) در کالاهایی خوابیده که مدتی است فروش نرفته‌اند. این پول نقد است، نه سود؛ در هدف حساب نشده.`, basis: 'cash' });
  }
  return steps;
}

/** The proposal in one sentence: where the number comes from. */
export function proposalLine(p) {
  const extra = Number(p.extra);
  return `سود خالص معمول یک ماه شما ${toman(p.baseline)} است (میانگین ۹۰ روز اخیر)${extra > 0 ? ` و ابزارهای اپ می‌توانند حدود ${toman(extra)} به آن اضافه کنند` : ''}.`;
}
