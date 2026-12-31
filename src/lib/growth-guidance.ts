import { strategy } from './growth-strategy.ts';
import { quality, forecastText } from './growth-quality.ts';
import { portfolioRequest, restockRequest } from './assistant.mjs';
import { componentSummary } from './growth-components.ts';
import { managerCycle } from './growth-cycle.ts';
import {
  preview,
  scenario,
  parseLimits,
  personalPrompt,
  type Dialogue,
  type Turns,
} from './growth-dialog.ts';
import { interpret, memoryOf } from './growth-memory.ts';
import type { Cause } from './growth-causes';
import { arm, type Impact } from './growth-impact.ts';
import { dayBrief, compareGoal, type TargetPlan } from './growth-target.ts';
import { assess, reviewAdvice, learn, schedule, type Observation } from './growth-review.ts';
import { tracks, diagnose, coachingPlan, plusDays, barriers, nextStep, reflection } from './coaching.mjs';
import { goalSteps, basisText } from './goal.mjs';
import { splitChange } from './whyweek.mjs';
import { toman } from './explain.mjs';
import type { WeekDrivers } from './whyweek.mjs';
import type { GoalProposal, GoalExecution, GoalRecording, GoalCosts } from '../modules/goals';
import type { Journal, Plan, Snapshot, Past } from '../modules/coaching';

const fa = (n: number) => n.toLocaleString('fa-IR', { maximumFractionDigits: 1 });
export const toolFocus: Record<string, string> = {
  calls: 'orders',
  winback: 'orders',
  replenish: 'orders',
  inquiries: 'orders',
  carts: 'orders',
  till: 'basket',
  bundles: 'basket',
  price: 'margin',
  wholesale: 'margin',
  costs: 'margin',
  leaks: 'margin',
  acquisition: 'market',
  campaigns: 'market',
  markdown: 'stock',
  stockouts: 'stock',
  dead: 'stock',
  preorders: 'strategy',
};
export type Inputs = {
  w: WeekDrivers;
  proposal: GoalProposal;
  recording: GoalRecording | null;
  execution: GoalExecution | null;
  costs: GoalCosts | null;
  customers: { total: number; risk: number; opportunity: number; date: string };
  signals: { restock: number; competitors: number; prices: number; credit: number; calls: number };
  campaigns: { measured: number; negative: number };
};
export type Finding = {
  focus: string;
  source: string;
  value: string;
  question: string;
  href: string;
  priority: number;
};
export function guidance(s: Snapshot, x: Inputs, j: Journal) {
  const { w, proposal, recording: r, execution: e, costs, customers: c, signals: f, campaigns } = x;
  const stock = Math.max(0, ...proposal.levers.map((l) => l.out_now ?? 0));
  const base = diagnose(w, stock);
  const findings: Finding[] = [];
  const add = (
    focus: string,
    source: string,
    value: string,
    question: string,
    href: string,
    priority = 0,
  ) => {
    findings.push({ focus, source, value, question, href, priority });
  };
  const gap = (s.shortfall ?? 0) > 0;
  if (r && !r.complete)
    add(
      'records',
      'کنترل ثبت',
      fa(r.silent_n) + ' روز بدون ثبت در روزهای معمولاً شلوغ' + (r.cash_over_found ? ' و اختلاف صندوق' : ''),
      'فروش ثبت نشده یا فروشگاه تعطیل بوده؟ اول با صندوق تطبیق بده.',
      '/goal',
      110,
    );
  const weak = base.key === 'records' || proposal.new_store === true;
  if (weak)
    add(
      'records',
      'سابقه فروش',
      base.key === 'records'
        ? base.why
        : 'سابقه فروش کمتر از ۹۰ روز است. مقایسه با ۱۲ هفته پیش ممکن است گمراه‌کننده باشد.',
      'کدام هفته کامل و قابل مقایسه است؟',
      '/report',
      100,
    );
  else {
    add(
      base.key,
      'فروش هفتگی',
      base.why,
      tracks[base.key][4],
      '/report',
      base.key === 'market' ? 10 : gap ? 76 : 65,
    );
    const parts = splitChange(w.week, w.usual);
    if (parts) {
      for (const k of ['orders', 'basket', 'margin'] as const) {
        const n = parts[k];
        if (n >= -0.5) continue;
        add(
          k,
          'تفکیک تغییر سود',
          { orders: 'تعداد فاکتور', basket: 'مبلغ متوسط فاکتور', margin: 'حاشیه سود' }[k] +
            ' · سهم کاهشی ' +
            toman(-n) +
            ' در مقایسه با هفته معمول',
          tracks[k][4],
          '/report',
          k === 'margin' && !gap ? 77 : 40,
        );
      }
    }
  }
  if (c.total > 0) {
    const fresh = c.date >= plusDays(s.asOf, -7);
    add(
      'orders',
      'رفتار مشتریان',
      'از ' +
        fa(c.total) +
        ' مشتری، ' +
        fa(c.risk) +
        ' نفر در گروه «احتمال از دست رفتن» و ' +
        fa(c.opportunity) +
        ' نفر در گروه «فرصت رشد» هستند.' +
        (fresh ? '' : ' · تحلیل بیش از یک هفته قدمت دارد'),
      'آیا افت مراجعه با زمان خرید دوباره مشتریان قبلی هم‌زمان است؟',
      '/customers',
      fresh && c.risk > 0 && base.key === 'orders' ? 78 : 0,
    );
  }
  if (s.newBuyers != null && s.returning != null)
    add(
      'market',
      'خریداران هفته',
      fa(s.newBuyers) + ' خریدار تازه و ' + fa(s.returning) + ' خریدار برگشتی شناسایی شده‌اند.',
      'کدام مسیر آشنایی به خرید واقعی رسید؟',
      '/acquisition',
      s.newBuyers === 0 && s.returning > 0 && gap ? 72 : 0,
    );
  if (stock > 0 || f.restock > 0)
    add(
      'stock',
      'موجودی و پیش‌بینی تقاضا',
      fa(stock) +
        ' کالای ناموجود در تحلیل کسری و ' +
        fa(f.restock) +
        ' قلم با پیشنهاد خرید در پیش‌بینی هفت روز اخیر',
      'قبل از سفارش، کدام کسری را با شمارش واقعی تأیید می‌کنی؟',
      '/forecast',
      stock > 0 && gap ? 86 : f.restock ? 48 : 30,
    );
  if (proposal.dead_stock?.products)
    add(
      'stock',
      'کالای راکد',
      fa(proposal.dead_stock.products) +
        ' کالای راکد به ارزش خرید ' +
        toman(proposal.dead_stock.cash) +
        ' شناسایی شده است.',
      'چه بخشی از این موجودی هنوز مشتری دارد؟',
      '/pricing',
      35,
    );
  if (costs && costs.source !== 'none')
    add(
      'margin',
      'هزینه‌های دوره',
      toman(costs.expenses) +
        ' هزینه ' +
        (costs.source === 'books' ? 'دفتر' : 'برآوردی ثابت') +
        ' و ' +
        toman(costs.after) +
        ' سود پس از هزینه‌ها',
      'اگر فروش بیشتر شود کدام هزینه هم بیشتر می‌شود؟',
      '/goal',
      costs.after < 0 ? 90 : 15,
    );
  if (f.credit || f.prices)
    add(
      'margin',
      'هشدارهای باز هفته',
      fa(f.credit) + ' مورد اعتبار و ' + fa(f.prices) + ' مورد قیمت یا سود کالا',
      'کدام قیمت یا شرط فروش نیاز به بررسی دارد؟',
      '/insights',
      45,
    );
  if (f.competitors)
    add(
      'strategy',
      'بازار و رقبا',
      fa(f.competitors) + ' مورد باز مرتبط با رقبا در هفته اخیر',
      'کالا، کیفیت و شرایط تحویل واقعاً یکسان‌اند؟',
      '/competitors',
      54,
    );
  if (campaigns.measured)
    add(
      'market',
      'نتیجه کمپین‌ها',
      fa(campaigns.negative) +
        ' نتیجه غیرمثبت از ' +
        fa(campaigns.measured) +
        ' نتیجه سنجیده در حداکثر ۲۰ کمپین اخیر دوره',
      'قبل از تکرار، نتیجه گروه مقایسه و هزینه را بررسی کن.',
      '/goal/decisions',
      campaigns.negative ? 62 : 0,
    );
  if (e && e.behind_days > 0)
    add(
      'team',
      'پیگیری هدف سود توسط مربی',
      fa(e.acted_days) +
        ' روز با ثبت پیگیری جبران توسط مربی از ' +
        fa(e.behind_days) +
        ' روز زیر خط کنترل سود',
      'در چه روزهایی نیاز به هماهنگی بیشتری با مربی داشتی؟',
      '/goal',
      e.acted_days === 0 ? 55 : 25,
    );
  findings.sort((a, b) => b.priority - a.priority);
  const lead = findings[0];
  const clean = j.history.filter((h) => !h.review.disrupted || h.review.decision === 'stop');
  const last = clean[0];
  const repeat =
    last?.review.decision === 'repeat' && last.metric
      ? learn(j.history, last.focus, last.metric).preferred
      : undefined;
  const reconsider =
    last?.review.decision === 'repeat' &&
    (!repeat ||
      repeat.action !== last.action ||
      repeat.tactic !== last.tactic ||
      repeat.counter !== last.counter ||
      repeat.unit !== last.unit ||
      lead.focus === 'records');
  const history = reconsider
    ? [{ ...last, review: { ...last.review, decision: 'adapt' } }, ...clean.slice(1)]
    : clean;
  const plan = coachingPlan({ key: lead.focus }, j.profile, history);
  if (
    lead.focus !== 'records' &&
    j.history[0]?.review.decision === 'stop' &&
    j.history[0].focus === lead.focus
  ) {
    plan.choice = findings.find((f) => f.focus !== lead.focus && f.priority > 0)?.focus ?? plan.choice;
  }
  const steps = goalSteps(proposal, { callsToday: f.calls })
    .filter((t) => toolFocus[t.key])
    .map((t) => ({
      key: t.key,
      focus: toolFocus[t.key],
      title: t.title,
      minutes: t.minutes,
      href: t.href,
      why: t.why,
      basis: t.key === 'dead' ? 'ارزش خرید' : basisText(t.basis),
      fits: t.minutes <= (j.profile.minutes ?? 15),
    }))
    .sort(
      (a, b) =>
        Number(b.focus === plan.choice) - Number(a.focus === plan.choice) || Number(b.fits) - Number(a.fits),
    );
  const reason =
    plan.choice === lead.focus
      ? lead.value
      : (j.history[0]?.review.decision === 'repeat'
          ? 'در مرور قبل ادامه روش را انتخاب کردی.'
          : 'در مرور قبل توقف روش را انتخاب کردی. این مسیر جایگزین را بررسی کن.') +
        ' نشانه اصلی فعلی · ' +
        lead.value;
  return { findings, steps, plan, reason, reconsider };
}

export const metrics: Record<string, string> = {
  goods: 'درآمد کالا پس از تخفیف (تومان)',
  orders: 'تعداد فاکتور',
  basket: 'متوسط فاکتور (تومان)',
  weeklyProfit: 'سود هفته (تومان)',
  newBuyers: 'خریداران جدید شناسایی‌شده',
  returning: 'خریداران برگشتی شناسایی‌شده',
};
export function observed(s: Snapshot, k: string) {
  const v = s[k as keyof Snapshot];
  return Object.hasOwn(metrics, k) && typeof v === 'number' && Number.isFinite(v) ? Math.round(v) : null;
}
export const counters: Record<string, [string, string, string, string]> = {
  close: ['records', 'بستن صندوق ثبت‌شده در حسابداری', 'ثبت', '/accounting'],
  expenses: ['margin', 'سند هزینه ثبت‌شده و برگشت‌نخورده', 'سند', '/accounting'],
  stocktake: ['stock', 'کالای متمایز با اصلاح موجودی ثبت‌شده', 'کالا', '/accounting'],
  prices: ['strategy', 'قیمت ثبت‌شده رقیب، شامل رصد خودکار کالای موجود', 'قیمت', '/competitors'],
  inquiries: ['market', 'پرس‌وجوی مشتری ثبت‌شده در فروشگاه', 'پرس‌وجو', '/inquiries'],
  followup: ['orders', 'استعلام دارای پیگیری ثبت‌شده', 'پیگیری', '/inquiries'],
  reasons: ['records', 'علت برگشت ثبت‌شده در فروشگاه', 'ثبت', '/returns'],
  contacts: ['orders', 'تماس یا پیام شخصی ثبت‌شده در فروشگاه', 'ارتباط', '/#calls-h'],
  addons: ['basket', 'پیشنهاد مکمل ثبت‌شده در صندوق‌های فروشگاه', 'پیشنهاد', '/sell'],
  decisions: ['team', 'تصمیم من درباره یافته‌های کیمیا', 'تصمیم', '/insights'],
};
export function milestones(a: Plan, today: string) {
  const duration = 1 + Math.round((Date.parse(a.due) - Date.parse(a.started)) / 86400000);
  if (!(duration > 0 && duration <= 93)) return [];
  if (today > a.due)
    return [{ end: a.due, target: a.target, left: Math.max(0, a.target - a.done), label: 'پایان دوره' }];
  const days = Math.max(
    1,
    Math.min(duration, 1 + Math.round((Date.parse(today) - Date.parse(a.started)) / 86400000)),
  );
  return [...new Set([1, 7, 30, duration].map((k) => Math.min(k, duration)))]
    .map((k) => {
      const end = Math.min(duration, k * Math.ceil(days / k));
      const target = Math.ceil((a.target * end) / duration);
      return {
        end: plusDays(a.started, end - 1),
        target,
        left: Math.max(0, target - a.done),
        label:
          k === duration
            ? 'پایان دوره'
            : k === 1
              ? 'امروز'
              : k === 7
                ? 'پایان هفته برنامه'
                : 'پایان ماه برنامه',
      };
    })
    .filter((m, i, items) => items.findLastIndex((v) => v.end === m.end) === i);
}
export function managerPractice(h: Past[], focus: string) {
  const plans = h.filter((a) => !a.review.disrupted && a.focus === focus);
  const checks = plans.filter((a) => a.checks.some((c) => !c.automatic)).length;
  const tested = plans.filter(
    (a) =>
      a.checks.some((c) => !c.automatic) &&
      a.review.outcome !== 'unknown' &&
      a.hypothesis &&
      a.review.reflection,
  ).length;
  const level = tested >= 2 ? 3 : checks >= 2 ? 2 : plans.length ? 1 : 0;
  const advice = [
    'یک آزمایش کوتاه تعریف کن.',
    'در دو دوره پیشرفت را حین اجرا ثبت کن.',
    'در دو دوره، فرضیه و شواهد نتیجه را مرور کن.',
    'بررسی کن کدام روش را می‌توان به همکار دیگری آموزش داد.',
  ][level];
  return { level, checks, tested, cycles: plans.length, advice };
}

const feasibility =
  /هدف(?:م| من| فروش| درآمد| سود)? (?:واقع.?بینانه|شدنی|دست.?یافتنی|قابل تحقق|منطقی)|توان رسیدن به هدف|ظرفیت رشد فروشگاه/;
const performance =
  /کیفیت پیشنهاد|کارنامه (?:مربی|کوچینگ|کیمیا)|دقت پیشنهاد|خطای پیش.?بینی مربی|نرخ موفقیت پیشنهاد/;
const topic =
  /تمرین مدیریت|تمرین مدیر|چرخه رشد|حافظه فروشگاه|حافظهٔ فروشگاه|ریشه افت فروش|اثر واقعی اقدام|اگر امروز جواب نداد|سهم هر اقدام|برنامه جبران امروز|مربی رشد|کوچینگ|تعهد من|برنامه رشد|تعهد امروز|جلسه رشد|مسیر رشد/;
const obstacles: Record<string, RegExp> = {
  clarity: /نمی.?دونم چطور|روش کار.*مبهم|از کجا شروع کنم/,
  motivation: /انگیزه ندار|اولویت من نیست|برام مهم نیست/,
  time: /وقت ندار|کمبود وقت|وقتم کم|زمان ندار|نرسیدم/,
  money: /بودجه ندار|پول ندار|هزینه زیاد/,
  staff: /نیرو ندار|تنها هستم|کارمند ندار/,
  stock: /موجودی ندار|کالا ندار|ناموجود/,
  worry: /می‌ترسم|نگرانم|میترسم/,
  fit: /اثر نداشت|جواب نداد|نتیجه نگرفتم/,
  skills: /بلد نیستم|چی بگم/,
};
export function growthIntent(message: string, history: { role: string; text: string }[]) {
  if (feasibility.test(message) || performance.test(message) || topic.test(message)) return true;
  // Preserve the goal, its horizon and any earlier portfolio edits.
  if (portfolioRequest(message, history) || restockRequest(message)) return false;
  if (/بودجه|سقف هزینه/.test(message) && !/کمپین|اشتراک|خرید کالا|حاشیه سود|هدف|ماهه/.test(message)) {
    const limit = parseLimits(message);
    if (limit.value.budget != null || limit.question) return true;
  }
  const restriction = parseLimits(message);
  if (
    restriction.value.contacts ||
    restriction.value.smsOnly ||
    restriction.value.noSms ||
    restriction.value.addons ||
    ((restriction.question || restriction.value.minutes != null) &&
      /وقت|فرصت|زمان|تا ساعت|امروز|تماس|زنگ|پیامک|ربع|محدودیت|فقط پیام|فقط واتساپ|فقط تلگرام/.test(message))
  )
    return true;
  const previous = history.at(-1);
  if (
    previous?.role === 'assistant' &&
    previous.text.startsWith('مربی رشد · ') &&
    previous.text.includes('ساعت را مثل') &&
    /[۰-۹٠-٩0-9]/.test(message)
  )
    return true;
  return (
    previous?.role === 'assistant' &&
    previous.text.startsWith('مربی رشد · ') &&
    ((/^(?:بله|آره|تأیید|تایید)$/.test(message.trim()) && previous.text.includes('اجازه تماس مشروط است')) ||
      /چرا|مانع|قبلی|قبل|آموختم|یاد گرفت|انجام دادم|ساده‌تر|کوچک‌تر|راه دیگر|تغییر|فردا چه|تعهد دیروز|بعدی|ادامه|پیشرفت|فرضیه|فاصله تا هدف|سهم هر اقدام|نتیجه برنامه|کدام روش|قرار بعدی|مرور هفتگی|چقدر مانده/.test(
        message,
      ) ||
      Object.values(obstacles).some((re) => re.test(message)) ||
      Object.keys(parseLimits(message).value).length > 0 ||
      !!parseLimits(message).question)
  );
}
export function coachResponse(
  message: string,
  j: Journal,
  g: ReturnType<typeof guidance> &
    Dialogue & {
      assessment?: Observation;
      day?: TargetPlan | null;
      roots?: Cause[];
      proof?: { impact?: Impact };
      finalDay?: { text: string };
    },
  today: string,
  history: Turns = [],
) {
  const a = j.active;
  const k = a?.focus ?? g.plan.choice;
  const latest = j.history[0];
  const obstacle = Object.keys(obstacles).find((id) => obstacles[id].test(message));
  const previous = /قبلی|قبل|آموختم|یاد گرفت/.test(message);
  const title =
    latest && !obstacle && (previous || (!a && /کدام روش|تکرار کنم|نتیجه برنامه/.test(message)))
      ? latest.focus
      : k;
  const prefix = 'مربی رشد · ' + tracks[title][0] + '\n';
  const limitQuestion = scenario(message, history, today).question;
  if (limitQuestion && /تا ساعت|وقت|دقیقه|تماس|پیامک|زنگ|ربع/.test(message)) return prefix + limitQuestion;
  if (feasibility.test(message)) {
    const s = g.day && strategy(g.day.pace, today, g.day.guard);
    return (
      prefix +
      (s
        ? s.advice +
          ' ' +
          s.goals
            .map(
              (r) =>
                (r.key === 'sales' ? 'فروش' : 'سود') +
                ' لازم در هفت روز ' +
                fa(r.required) +
                ' تومان، سابقه تحقق در ' +
                fa(r.hits) +
                ' هفته از ' +
                fa(s.n),
            )
            .join(' · ')
        : g.day?.pace.forecast?.coverage?.blocked ||
          'هدف فعال، اطلاعات به‌روز، هشت هفته تقویمی معتبر و دست‌کم هفت روز فرصت را بررسی کن. فعلاً شواهد برای قضاوت کافی نیست.')
    );
  }
  if (performance.test(message)) {
    const q = quality(j, today);
    return (
      prefix +
      q.summary +
      ' عدد مثبتِ تغییر فاصله یعنی کاهش کسری. این همراهی اثر قطعی اقدام را نشان نمی‌دهد. ' +
      q.byLabel
        .slice(0, 4)
        .map((g) => g.label + ' · ' + fa(g.wins) + ' موفق از ' + fa(g.n))
        .join('، ') +
      (q.excluded.length ? ' دوره‌های کنارگذاشته‌شده · ' + q.excluded.join('، ') : '')
    );
  }
  if (/تمرین مدیر|چرخه رشد|مهارت من/.test(message)) {
    const m = managerCycle(j, k, today);
    return (
      prefix +
      m.summary +
      ' ' +
      (a?.practice ? a.practice.task + ' ' + m.question : m.prompt) +
      ' ' +
      m.change
    );
  }
  if (/حافظه|از این فروشگاه چه/.test(message)) {
    const rows = interpret(memoryOf(j), today, j.profile).rows;
    return (
      prefix +
      (rows.length
        ? rows.map((r) => r.message + ' درس تو «' + r.lesson + '»').join('\n') +
          ' خرید مرتبط به تنهایی اثر اقدام را ثابت نمی‌کند.'
        : 'هنوز روش قابل بررسی ثبت نشده است. در پایان برنامه، مانع اجرا و نتیجه را ثبت کن.')
    );
  }
  const proposed = preview(message, j, g, today, history);
  if (proposed) return prefix + proposed;
  if (/علت افت|ریشه افت|ریشه‌یابی|چرا فروش.*کم|چرا فروش.*افت/.test(message)) {
    const row = g.roots?.[0];
    return (
      prefix +
      (row
        ? (row.strength ? 'فرضیه برای بررسی · ' : 'شاهد کافی نداریم · ') +
          row.title +
          ' · ' +
          row.support +
          ' ' +
          row.against +
          ' ' +
          (row.path?.join(' ') ?? row.test)
        : 'با داده موجود علت مشخصی را نمی‌توان ترجیح داد.')
    );
  }
  if (/اثر واقعی|سنجش اثر|چقدر اثر|اثر اقدام/.test(message)) {
    const result = a ? g.proof?.impact : latest?.review.impact;
    return (
      prefix +
      (result
        ? result.message +
          ' ' +
          result.more +
          (result.kind === 'history' && result.warning ? ' ' + result.warning : '')
        : 'ابتدا یک اقدام مشخص را ثبت کن. برای سنجش، هزینه و روزهای قابل مقایسه لازم است.')
    );
  }
  if (a?.experiment && /برنامه جبران امروز|تعهد امروز|قرار بعدی/.test(message))
    return (
      prefix +
      'تقویم مقایسه امروز · ' +
      arm(a.experiment, today) +
      ' · ' +
      a.tactic +
      ' . برای جدا ماندن نتیجه، روش تازه را تنها در روز تعیین‌شده اجرا کن.'
    );
  if (/اگر امروز جواب نداد|فردا چه|تعهد دیروز/.test(message)) {
    const end = a ? g.finalDay : latest?.review?.finalDay;
    if (end) return prefix + end.text + ' تغییر فروش کل فروشگاه اثر این کار را به‌تنهایی مشخص نمی‌کند.';
    if (a?.assignment)
      return (
        prefix +
        'اگر به تعداد تعهد نرسیدی، اول مانع اجرا را بررسی کن. اگر انجام شد ولی سهم هدف باقی ماند، نتیجه هر ارتباط یا پیشنهاد و سود را بررسی کن. فردا پیش از بستن برنامه، نتیجه روز کامل را ببین.'
      );
  }
  if (/سهم هر اقدام/.test(message) && !a && latest?.review.components?.length)
    return (
      prefix +
      componentSummary(latest) +
      '\nاثر مستقل بدون گروه مقایسه معلوم نیست. برآوردهای گزارش‌شده را با هم جمع نکن.'
    );
  if (/برنامه جبران امروز|فاصله تا هدف|برای هدف امروز|چقدر فروش اضافه|سهم هر اقدام/.test(message)) {
    if (!g.day)
      return prefix + 'هدف درآمد یا سود فروشگاه را تعیین کن تا برنامه امروز را با فاصله واقعی بسنجیم.';
    const current = g.day;
    const second = current.lines[1];
    return (
      prefix +
      (current.pace.date !== today ? 'نمای تاریخ تحلیل، ثبت مستقیم امروز غیرفعال است. ' : '') +
      dayBrief(current) +
      (g.finalDay ? ' ' + g.finalDay.text : '') +
      (second
        ? ' سپس ' +
          fa(second.count) +
          ' ' +
          (second.key === 'contacts' ? 'ارتباط' : 'پیشنهاد مکمل') +
          ' با سهم ' +
          toman(second.assigned) +
          ' از فروش اضافه.'
        : '') +
      (a?.baseline?.pace
        ? ' ' + compareGoal(a.baseline.pace, current.pace) + ' تعهد قبلی بدون انتخاب تو تغییر نمی‌کند.'
        : '')
    );
  }
  if (obstacle) {
    const before = j.history.find(
      (v) =>
        !v.review.disrupted &&
        v.checks.some((c) => c.barrier === obstacle) &&
        v.review.outcome === 'met' &&
        (!v.experiment || v.review.impact?.status === 'gain') &&
        v.review.decision === 'repeat' &&
        (!v.metric || reviewAdvice(v, v.review).kind === 'promising'),
    );
    return (
      prefix +
      (obstacle === 'time'
        ? 'چند دقیقه فرصت داری؟ مثلاً پنج دقیقه یا کمتر؟'
        : obstacle === 'staff' && (j.profile?.team ?? 1) === 1
          ? 'یک بخش کوچک را خودت انتخاب کن.'
          : barriers[obstacle][1]) +
      (before
        ? ' قبلاً با همین مانع نوشته بودی که به نتیجه رسیدی. درس تو «' + before.review.lesson + '».'
        : '') +
      ' کدام بخش را می‌توانی امروز امتحان کنی؟'
    );
  }
  if (/کدام روش|تکرار کنم/.test(message)) {
    const plan = a ?? latest;
    if (!plan?.metric) return prefix + 'برای مقایسه روش‌ها یک معیار عددی در مرحله هدف انتخاب کن.';
    if (g.plan?.choice === 'records' && plan.focus !== 'records')
      return prefix + 'اول کامل بودن ثبت فروش را بررسی کن. ' + g.reason;
    const m = learn(j.history, plan.focus, plan.metric);
    return (
      prefix +
      metrics[plan.metric] +
      ' · ' +
      m.summary +
      (m.preferred
        ? ' روش پیشنهادی «' + (m.preferred.tactic || m.preferred.action) + '».'
        : m.avoid.length
          ? ' روش نیازمند بازبینی «' + (m.avoid[0].tactic || m.avoid[0].action) + '».'
          : '')
    );
  }
  if (/نتیجه برنامه/.test(message)) {
    const plan = a ?? latest;
    if (!a && latest?.forecastRecord) return prefix + forecastText(latest);
    if (!plan?.metric) return prefix + 'برای مقایسه به برنامه با هدف عددی نیاز داریم.';
    const r = assess(plan, a ? g.assessment : latest.review.observation);
    const advice = a ? undefined : reviewAdvice(latest, latest.review);
    return (
      prefix +
      metrics[plan.metric] +
      ' · ' +
      (plan.portfolio
        ? 'مقایسه درآمد و سود اقتصادی پس از پایان دوره و ثبت هزینه و زمان انجام می‌شود.'
        : r.reason) +
      (r.eligible ? ' تغییر ' + fa(r.delta!) + ' است. ' : '') +
      (advice && r.eligible ? advice.question : a && r.eligible ? 'چه عامل دیگری هم تغییر کرده؟' : '')
    );
  }
  if (a && /قرار بعدی|مرور هفتگی|مرور ماهانه/.test(message)) {
    const session = a.checks.find((c) => c.session)?.session;
    const when = schedule(a, today);
    return (
      prefix +
      (session?.due ? 'موعد قرار من' : when.label) +
      ' · ' +
      new Date(session?.due ?? when.date).toLocaleDateString('fa-IR', { timeZone: 'UTC' }) +
      ' · ' +
      (session
        ? 'قرار تو «' +
          session.next +
          '» با اطمینان ' +
          fa(session.confidence) +
          ' از ۱۰ بود. چه کمکی لازم داری؟'
        : reflection(a, today))
    );
  }
  if (previous)
    return (
      prefix +
      (latest
        ? 'در «' +
          tracks[latest.focus][0] +
          '» نوشته بودی «' +
          latest.review.lesson +
          '». ' +
          (latest.review.reflection ?? '') +
          ' این بار کدام بخش را نگه می‌داری؟'
        : 'هنوز دوره‌ای را نبسته‌ای. چه نتیجه‌ای می‌خواهی در اولین مرور بسنجی؟')
    );
  if (/چرا|فرضیه/.test(message)) {
    const related = g.findings.find((f) => f.focus === k);
    return (
      prefix +
      (related?.value ?? g.reason) +
      ' ' +
      (a?.hypothesis
        ? 'فرض تو «' + a.hypothesis + '». ' + (a.disproof ? 'نشانه رد آن «' + a.disproof + '». ' : '')
        : '') +
      (related?.question ?? tracks[k][4])
    );
  }
  if (/مانع|راه دیگر|ساده‌تر|کوچک‌تر|تغییر/.test(message)) {
    const b = a?.checks.find((v) => v.barrier !== 'none')?.barrier ?? g.plan.repeated;
    return (
      prefix +
      (b ? barriers[b][1] : g.plan.tip) +
      ' اگر فقط پنج دقیقه فرصت داشته باشی کدام بخش را انجام می‌دهی؟'
    );
  }
  if (a) {
    const now = fa(a.done) + ' از ' + fa(a.target) + ' ' + a.unit + ' ثبت شده. ';
    return (
      prefix +
      now +
      (/انجام دادم/.test(message)
        ? 'این پیام پیشرفت را تغییر نمی‌دهد. ' + reflection(a, today)
        : nextStep(a, today))
    );
  }
  return (
    prefix +
    g.reason +
    ' ' +
    (g.findings.find((f) => f.focus === k)?.question ?? tracks[k][4]) +
    ' ' +
    personalPrompt(j.profile ?? {}, k) +
    ' می‌توانی بگویی «فقط ۲ دقیقه وقت دارم» یا بپرسی «حافظه فروشگاه چه می‌گوید؟».'
  );
}
