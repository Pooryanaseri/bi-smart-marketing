// «هدف سود» (0140, 0141): goals for 1, 3, 6 or 12 months in plain words — % of the goal reached against % of the
// time gone, the growth aimed and the growth at today's pace — and today's steps ranked by the profit each tool can
// add. Pure (tested in tests/goal.test.mjs): the numbers come from public.goal_plan; nothing here invents one.
import { toman } from './explain.mjs';

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const decFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 });
const pctFmt = (v) => `${intFmt.format(Math.round(v * 100))}٪`;
/** a percentage already in % (12.5 -> «۱۲٫۵٪»), with its sign said in words */
export const pct = (v) => (v == null ? '—' : Number(v) < 0 ? `منفی ${decFmt.format(-Number(v))}٪` : `${decFmt.format(Number(v))}٪`);
export const MONTHS_FA = ['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر', 'آبان', 'آذر', 'دی', 'بهمن', 'اسفند'];
// a goal is 3, 6 or 12 months: a single month is too short to judge (one slow week decides it); the month stays in history only
export const HORIZONS = [3, 6, 12];
export const HORIZON_FA = { 1: 'این ماه', 3: '۳ ماهه', 6: '۶ ماهه', 12: 'یک ساله' };

/** 0176: said beside every proposed goal, so it is read as a plan, not a promise. */
export const GOAL_PROMISE = 'هدف برنامه است، نه تضمین: عدد پیشنهادی روند خود فروشگاه است به‌اضافه فقط ابزارهایی که به کار می‌برید، به اندازه شاهدشان. اگر وسط راه معلوم شود دست‌یافتنی نیست، همین‌جا زود و صریح گفته می‌شود.';

/** Every tool of the app that can add profit, where it lives, and what it is called. */
export const TOOLS = {
  calls: { label: '💬 پیام شخصی به مشتری‌های همیشگی که مدتی نیامده‌اند', href: '/#calls-h' },
  winback: { label: '💬 پیام بازگشت به مشتری‌هایی که در حال رفتن‌اند', href: '/?more=1#money-h' },
  till: { label: '🛒 پیشنهاد کالای مکمل سر صندوق', href: '/sell' },
  price: { label: '🏷️ افزایش پله‌ای قیمت کالاهایی که جا دارند', href: '/pricing' },
  replenish: { label: '🔁 یادآوری «وقت خرید دوباره»', href: '/replenishment' },
  inquiries: { label: '❓ پیگیری استعلام‌های بی‌نتیجه', href: '/inquiries' },
  carts: { label: '🧺 یادآوری سبدهای نیمه‌کاره سایت', href: '/carts' },
  acquisition: { label: '🎁 مشتری تازه از لینک هدیه، استوری و همکار فروش', href: '/gifts' },
  campaigns: { label: '📣 کمپین‌هایی که سودشان با گروه مقایسه ثابت شده (ویژه، تولد، فروش مکمل…)', href: '/uplift' },
  markdown: { label: '📦 تخفیف پله‌ای سودآور برای کالای راکد', href: '/pricing' },
  preorders: { label: '📝 پیش‌فروش: کالای تازه‌ای که رزرو شده', href: '/preorders' },
  bundles: { label: '🧩 بسته‌های پیشنهادی منتظر تأیید شما', href: '/basket' },
  wholesale: { label: '🏬 قیمت عمده پله‌ای به‌جای تخفیف دستی', href: '/wholesale' },
  leaks: { label: '🚰 جلوی نشتی سود را بگیرید (قیمت عقب‌مانده، تخفیف دستی زیاد)', href: '/leaks' },
  costs: { label: '🧾 خرید ارزان‌تر: از تأمین‌کننده‌ای که همین کالا را ارزان‌تر داده', href: '/leaks#costs-h' },
  stockouts: { label: '📦 کالا را پیش از تمام شدن سفارش بدهید (فروشی که از دست رفت)', href: '/forecast#stockouts-h' },
};

/** Where a period stands: one line, a tone, the % reached against the % of time gone, and the projection. */
export function goalVerdict(s) {
  if (!s.goal) return null;
  const target = Number(s.goal.target), sofar = Number(s.profit_so_far), pace = Number(s.pace);
  const bar = target > 0 ? Math.min(100, Math.max(0, Math.round((sofar / target) * 100))) : 0;
  const early = s.days_elapsed < 5;
  const projection = early ? null : Number(s.projection);
  const percent = `${pct(s.achieved_pct)} هدف رسیده و ${pct(s.time_pct)} زمان گذشته است.`;
  const growth = s.goal.growth_pct != null
    ? `رشد هدف نسبت به روند معمول: ${pct(s.goal.growth_pct)}${!early && s.growth_so_far_pct != null ? `؛ با روند فعلی: ${pct(s.growth_so_far_pct)}` : ''}.` : '';
  const yoy = s.vs_last_year_pct != null ? `رشد سود تا امروز نسبت به همین بازه پارسال: ${pct(s.vs_last_year_pct)}.` : '';
  const base = { pct: bar, projection, percent, growth, yoy, projectedPct: early ? null : s.projected_pct };
  if (s.state === 'reached') {
    return { ...base, tone: 'good', headline: `هدف رسید: ${toman(sofar)} سود خالص از ${toman(target)}. 👏`, detail: 'هر سودی از اینجا بیشتر از هدف است.' };
  }
  if (s.state === 'ahead') {
    return { ...base, tone: 'good', headline: `جلوتر از برنامه‌اید: ${toman(sofar)} سود تا امروز؛ برنامه تا امروز ${toman(pace)} بود.`,
      detail: s.days_left > 0 ? `برای رسیدن به هدف، روزی ${toman(s.per_day_needed)} سود در ${intFmt.format(s.days_left)} روز باقی کافی است.` : '' };
  }
  return { ...base, tone: 'warn', headline: `${toman(pace - sofar)} عقب‌تر از برنامه‌اید: ${toman(sofar)} سود تا امروز؛ برنامه تا امروز ${toman(pace)} بود.`,
    detail: s.days_left > 0 ? `از فردا روزی ${toman(s.per_day_needed)} سود لازم است (${intFmt.format(s.days_left)} روز مانده). قدم‌های زیر به ترتیب سودشان است.`
      : 'دوره تمام شد؛ ببینید کدام قدم کمتر برداشته شد.' };
}

/** 0176: how much of a tool the goal counts, in words (weight by evidence; 0 when not used in 90 days). */
export function countedText(l) {
  const w = Number(l.weight ?? 1);
  if (l.unused) return 'در ۹۰ روز اخیر به کار نرفته؛ در هدف حساب نشده (اگر شروع کنید، با شاهدش حساب می‌شود).';
  if (w >= 1) return 'کامل در هدف حساب شده (سنجیده با گروه مقایسه).';
  if (w <= 0) return 'در هدف حساب نشده (هنوز داده‌ای نیست).';
  return `${pctFmt(w)} آن در هدف حساب شده (${w >= 0.5 ? 'نتیجه دیده‌شده یا برآورد از داده خودتان' : 'فرض؛ تا شاهد جمع شود'}).`;
}

const BASIS = {
  measured: 'سنجیده با گروه مقایسه', observed: 'از نتیجه کارهای قبلی شما (بدون گروه مقایسه)',
  estimated: 'برآورد از داده فروش خودتان', assumed: 'فرض محتاطانه تا داده کافی جمع شود', none: 'هنوز داده‌ای نیست؛ با استفاده از این ابزار شمرده می‌شود',
};
export const basisText = (b) => BASIS[b] ?? '';

const n = (v) => intFmt.format(Number(v ?? 0));
function why(l, callsToday) {
  switch (l.key) {
    case 'calls': return `${n(l.people)} مشتری همیشگی از موعد خریدشان گذشته‌اند. ${l.basis === 'observed'
      ? `از پیام‌های قبلی، ${pctFmt(l.rate)} ظرف ۱۴ روز خرید کردند، هر کدام با ${toman(l.per_buyer)} سود.`
      : `فرض محتاطانه: ${pctFmt(l.rate)} دوباره بخرند، با سود معمول هر فاکتور (${toman(l.per_buyer)}).`}${callsToday != null ? ` امروز ${n(callsToday)} نفر در فهرست پیام‌اند.` : ''}`;
    case 'winback': return l.basis === 'measured'
      ? `پیام‌های بازگشت قبلی شما، در مقایسه با کسانی که پیام نگرفتند، به ازای هر نفر ${toman(l.per_person)} سود اضافه آوردند (${n(l.treated)} نفر).`
      : `فرض محتاطانه: ${pctFmt(l.rate)} برگردند، با سود معمول هر فاکتور (${toman(l.per_order)}). پیام فقط با تأیید شما فرستاده می‌شود.`;
    case 'till': return `${pctFmt(l.share)} فاکتورها کالایی دارند که کالای مکملش شناخته شده است؛ ${l.basis === 'observed'
      ? `تا امروز ${pctFmt(l.acceptance)} پیشنهادها پذیرفته شد` : `فرض محتاطانه: ${pctFmt(l.acceptance)} بپذیرند`}، هر کدام با حدود ${toman(l.unit_profit)} سود.`;
    case 'price': return `${n(l.products)} کالا از روی واکنش فروش خودتان به قیمت جای افزایش دارند. نیمه‌راه بدترین حالت و حالت مورد انتظار حساب شده؛ ${Number(l.with_competitors) > 0 ? `برای ${n(l.with_competitors)} کالا قیمت پیشنهادی از میانه قیمت رقبا بالاتر نمی‌رود؛ ` : ''}هر تغییر قیمت با تأیید شماست.`;
    case 'replenish': return `${n(l.people)} مشتری به موعد خرید دوباره کالایی رسیده‌اند که مرتب می‌خرند. ${l.basis === 'measured'
      ? `یادآوری‌های قبلی شما، در مقایسه با کسانی که یادآوری نگرفتند، به ازای هر نفر ${toman(l.per_person)} سود اضافه آوردند (${n(l.treated)} نفر).`
      : `فرض محتاطانه: ${pctFmt(l.rate)} با یادآوری بخرند، با سود معمول هر فاکتور (${toman(l.per_order)}).`}`;
    case 'inquiries': return `${n(l.people)} نفر پرسیدند و هنوز نخریده‌اند (۹۰ روز اخیر). ${l.basis === 'observed' ? `${pctFmt(l.rate)} استعلام‌های شما به خرید رسیده است` : `فرض محتاطانه: ${pctFmt(l.rate)} با پیگیری بخرند`}.`;
    case 'carts': return `${n(l.people)} سفارش سایت شروع شد و پرداخت نشد (۳۰ روز اخیر)، میانگین هر سبد ${toman(l.avg_cart)}. ${l.basis === 'observed' ? `یادآوری‌های قبلی ${pctFmt(l.rate)} را برگرداند` : `فرض محتاطانه: ${pctFmt(l.rate)} با یادآوری بخرند`}.`;
    case 'acquisition': return `${n(l.people)} مشتری تازه از لینک‌های هدیه، استوری و همکار فروش در ۹۰ روز اخیر خرید کردند؛ سود خالصشان پس از پورسانت حساب شده (بدون گروه مقایسه).`;
    case 'campaigns': return `در یک سال گذشته این نوع کمپین‌ها در مقایسه با کسانی که پیام نگرفتند سود اضافه آوردند: ${(l.kinds ?? []).map((k) => toman(k.year)).join('، ')} در سال.`;
    case 'markdown': return `برنامه تخفیف پله‌ای برای ${n(l.products)} کالای راکد، در مقایسه با نگه‌داشتنشان، حدود ${toman(l.once)} سود یک‌باره دارد.`;
    case 'preorders': return `${n(l.units)} عدد از ${n(l.items)} کالای پیش‌فروش را ${n(l.people)} نفر رزرو کرده‌اند. با حاشیه سود ۹۰ روز اخیر فروشگاه (${pctFmt(l.margin)}) و ${l.basis === 'observed'
      ? `نرخ خرید واقعی رزروهای قبلی شما (${n(l.picked_up)} از ${n(l.judged)} نفر، ${pctFmt(l.rate)}؛ همان شماره از همان دسته در ۳۰ روز پس از رسیدن خرید)`
      : `فرض محتاطانه که ${pctFmt(l.rate)} رزروها به خرید برسند (تا ۲۰ رزرو سنجیده شود)`}، حدود ${toman(l.once)} سود یک‌باره دارد.`;
    case 'bundles': return `${n(l.proposed)} بسته پیشنهادی منتظر تأیید شماست. سود اضافه هر کدام با نصف سقف افزایش اثبات‌نشده (${decFmt.format(Number(l.uplift_pp))} واحد درصد) حساب شده، نه با سقف کامل؛ بسته‌های تأییدشده (${n(l.live)}) در سود خود فروشگاه دیده می‌شوند.`;
    case 'wholesale': return `${n(l.buyers)} مشتری عمده در ۱۸۰ روز اخیر ${toman(l.hand_discount)} تخفیف دستی گرفته‌اند${l.share != null ? ` (${pctFmt(l.share)} مبلغ)` : ''}. بیش از پله اول ${l.tiers_set ? 'قیمت عمده شما' : 'پیشنهادی'} (${decFmt.format(Number(l.tier_pct))}٪) در ماه حساب شده و فرض محتاطانه: نیمی از آن با پله‌های ثابت به‌جای چانه‌زنی بماند.`;
    case 'leaks': return [
      Number(l.stale_products) > 0 ? `${n(l.stale_products)} کالا با گران شدن خرید، گران نشده‌اند: ${toman(l.stale_amount)} در ۳۰ روز${Number(l.below_cost) > 0 ? ` (${n(l.below_cost)} کالا حالا زیر قیمت خرید فروخته می‌شود)` : ''}؛ کالاهایی که ابزار قیمت پیشنهاد داده جدا حساب شده‌اند.` : '',
      Number(l.discount_amount) > 0 ? `${n(l.discount_members)} نفر بیش از دو برابر معمول فروشگاه تخفیف دستی داده‌اند: ${toman(l.discount_amount)} بیش از سهم معمول در ۳۰ روز${Number(l.discount_net) < Number(l.discount_amount) ? `؛ سهم مشتری‌های عمده (ابزار عمده) کم شده` : ''}.` : '',
      `فرض محتاطانه: نیمی از آن با بازبینی برگردد. فروش زیر قیمت تمام‌شده و نسیه مانده در صفحه نشتی سود هستند ولی اینجا دوباره شمرده نمی‌شوند.`,
    ].filter(Boolean).join(' ');
    case 'costs': return `${n(l.products)} کالا را آخرین بار گران‌تر از قیمتی خریده‌اید که تأمین‌کننده دیگری در ۱۸۰ روز اخیر داده بود: با همین مقدار فروش ${toman(l.gap)} در ماه. فرض محتاطانه: نیمی از آن با خرید از همان تأمین‌کننده یا چانه‌زنی برگردد. این کالاها در ابزار قیمت و نشتی سود دوباره شمرده نمی‌شوند؛ به مشتری هم چیزی گران نمی‌شود.`;
    case 'stockouts': return `${n(l.products)} کالا در ۹۰ روز اخیر روزهایی کاملاً تمام بود${Number(l.out_now) > 0 ? ` (${n(l.out_now)} کالا همین حالا)` : ''}: با فروش روزانه همان کالا در روزهای موجود و سود هر عدد، حدود ${toman(l.lost_90)} سود از دست رفت. فرض محتاطانه: نیمی از آن با سفارش به‌موقع برگردد. فقط کالاهایی که موجودی‌شان دقیق ثبت می‌شود حساب شده‌اند.`;
    default: return '';
  }
}
const TITLE = {
  calls: (l, c) => `امروز به ${n(c ?? Math.min(5, l.people))} مشتری همیشگی که مدتی نیامده پیام بدهید`,
  winback: (l) => `پیام بازگشت به ${n(l.people)} مشتری که در حال رفتن‌اند`,
  till: () => 'سر صندوق، کالای مکمل را پیشنهاد بدهید (بدون تخفیف)',
  price: (l) => `قیمت ${n(l.products)} کالا را یک پله بالا ببرید`,
  replenish: (l) => `یادآوری خرید دوباره به ${n(l.people)} مشتری`,
  inquiries: (l) => `پیگیری ${n(l.people)} استعلام بی‌نتیجه`,
  carts: (l) => `یادآوری ${n(l.people)} سبد نیمه‌کاره سایت`,
  acquisition: () => 'لینک هدیه و همکار فروش را فعال نگه دارید و در استوری بگذارید',
  campaigns: () => 'کمپین‌هایی که سودشان ثابت شده را تکرار کنید',
  markdown: (l) => `تخفیف پله‌ای سودآور برای ${n(l.products)} کالای راکد`,
  preorders: (l) => `کالای پیش‌فروش را برای ${n(l.people)} نفری که رزرو کرده‌اند آماده و خبر کنید`,
  bundles: (l) => `${n(l.proposed)} بسته پیشنهادی را بررسی و تأیید کنید`,
  leaks: () => 'جلوی نشتی سود را بگیرید: قیمت‌های عقب‌مانده و تخفیف دستی بیش از معمول',
  wholesale: (l) => (l.tiers_set ? 'به عمده‌خرها فقط با پله‌های قیمت عمده تخفیف بدهید' : 'قیمت عمده پله‌ای بگذارید و تخفیف دستی را کنار بگذارید'),
  costs: (l) => `${n(l.products)} کالا را از تأمین‌کننده ارزان‌تر بخرید`,
  stockouts: (l) => `${n(l.products)} کالا را پیش از تمام شدن سفارش بدهید`,
};

/**
 * The owner's minutes a step takes (an estimate, said on the page): a call or a follow-up 2 minutes each (at most 20),
 * approving a ready message 2, reviewing a price 2 per product (at most 20), printing the counter sheet 5, a story or a
 * gift link 10, setting wholesale tiers 15, reviewing the leaks 10, a call to a cheaper supplier 10.
 */
const cap20 = (v) => Math.min(20, Math.max(1, Number(v ?? 1)));
export const STEP_MINUTES = {
  calls: (l, c) => 2 * cap20(c ?? Math.min(5, Number(l.people ?? 5))), winback: () => 2, till: () => 5,
  price: (l) => 2 * cap20(l.products), replenish: () => 2, inquiries: (l) => 2 * cap20(l.people), carts: () => 2,
  acquisition: () => 10, campaigns: () => 3, markdown: (l) => 2 * cap20(l.products), preorders: () => 5,
  bundles: (l) => cap20(l.proposed), wholesale: () => 15, leaks: () => 10, costs: () => 10, stockouts: () => 10,
};

/**
 * Today's steps: one per tool that can add profit, ranked by the profit each minute of the owner's time brings (the
 * month's profit, or a one-off's amount, over the step's minutes, STEP_MINUTES), with where to do it and why the number
 * is what it is (GR-09). Dead stock is cash to free, listed last.
 */
export function goalSteps(p, { callsToday } = {}) {
  const steps = [];
  for (const l of p.levers ?? []) {
    const monthly = Number(l.monthly), once = Number(l.once ?? 0);
    if (!(monthly > 0 || once > 0) || !TITLE[l.key] || !TOOLS[l.key]) continue;
    if (l.key === 'calls' && callsToday === 0) continue;
    const minutes = (STEP_MINUTES[l.key] ?? (() => 5))(l, callsToday);
    steps.push({ key: l.key, monthly, once, href: TOOLS[l.key].href, title: TITLE[l.key](l, callsToday), why: why(l, callsToday), basis: l.basis,
      minutes, perMinute: Math.round((monthly + once) / minutes) });
  }
  steps.sort((a, b) => b.perMinute - a.perMinute || (b.monthly + b.once) - (a.monthly + a.once));
  if (p.dead_stock?.products > 0 && Number(p.dead_stock.cash) > 0) {
    steps.push({ key: 'dead', monthly: 0, once: 0, minutes: 0, perMinute: 0, href: '/pricing', title: `${n(p.dead_stock.products)} کالای راکد را به پول برگردانید`,
      why: `${toman(p.dead_stock.cash)} (به قیمت خرید) در کالاهایی خوابیده که مدتی است فروش نرفته‌اند. این پول نقد است، نه سود؛ در هدف حساب نشده.`, basis: 'cash' });
  }
  return steps;
}

/** The proposal in one sentence: where the number comes from. */
export function proposalLine(p) {
  const extra = Number(p.extra);
  const months = Number(p.horizon_months ?? 1);
  const span = months === 1 ? 'یک ماه' : `${intFmt.format(months)} ماه`;
  const season = p.season_basis === 'last_year' && Math.abs(Number(p.season_index) - 1) >= 0.05
    ? ` (روند ۹۰ روز اخیر ${toman(p.run_rate)}، با فصل پارسال ${Number(p.season_index) > 1 ? 'بیشتر' : 'کمتر'})` : ' (با روند ۹۰ روز اخیر)';
  // 0176: the tools as the goal counts them (by evidence, used ones only); the rest is potential, not promised
  const potential = Number(p.potential_total ?? 0), counted = Number(p.levers_total ?? extra);
  const more = potential > counted + 1
    ? ` اگر ابزارهای دیگر را هم به کار ببرید تا ${toman(potential - counted)} بیشتر ممکن است، ولی تا شاهدش جمع نشود در هدف حساب نمی‌شود.` : '';
  return `سود خالص معمول ${span} شما ${toman(p.baseline)} است${season}${extra > 0
    ? ` و ابزارهایی که به کار می‌برید، به اندازه شاهدشان، حدود ${toman(extra)} به آن اضافه می‌کنند` : '؛ ابزاری که به کار رفته باشد و شاهد داشته باشد هنوز به آن اضافه نشده'}.${more}`;
}

/**
 * «کارنامه ابزارها» (0173): per tool, what it promised for the period, what it brought, how often it was used, and a
 * verdict. promised: the promise kept at the start of the period, else today's (marked) for the same span; realized by
 * its measure (a control group, else the observed result, else none yet). Pure (tested).
 */
const MEASURE = { measured: 'در برابر گروه مقایسه', observed: 'نتیجه دیده‌شده (بدون گروه مقایسه)', not_measured: 'هنوز سنجیده نمی‌شود' };
export function scorecardRows(card, levers = []) {
  const days = Number(card.days);
  const today = new Map(levers.map((l) => [l.key, Math.round(Number(l.monthly) * days / 30 + Number(l.once ?? 0))]));
  const rows = [];
  for (const t of card.tools ?? []) {
    if (!TOOLS[t.key]) continue;
    const kept = t.promised != null;
    const promised = kept ? Number(t.promised) : today.get(t.key) ?? null;
    const realized = t.realized == null ? null : Number(t.realized);
    const uses = t.uses == null ? null : Number(t.uses);
    if (!(promised > 0) && !(realized) && !(uses > 0)) continue;     // a tool with nothing to show
    let verdict;
    if (t.basis === 'not_measured') verdict = { tone: 'neutral', text: 'هنوز سنجیده نمی‌شود' };
    else if (uses === 0) verdict = { tone: 'warn', text: 'استفاده نشده' };            // not tried is not a failed tool
    else if (realized == null) verdict = { tone: 'neutral', text: uses > 0 ? 'هنوز نتیجه‌ای ثبت نشده (نمونه کم)' : 'استفاده نشده' };
    else if (promised > 0 && realized >= promised) verdict = { tone: 'good', text: 'به قولش رسید' };
    else if (promised > 0 && realized < promised / 2) verdict = { tone: 'bad', text: 'کمتر از نصف قولش' };
    else if (promised > 0) verdict = { tone: 'warn', text: 'نزدیک قولش' };
    else verdict = { tone: realized > 0 ? 'good' : 'bad', text: realized > 0 ? 'سود آورد' : 'سودی نیاورد' };
    rows.push({ key: t.key, label: TOOLS[t.key].label, href: TOOLS[t.key].href, promised, promisedToday: !kept && promised != null,
      realized, uses, basis: MEASURE[t.basis] ?? '', verdict });
  }
  return rows.sort((a, b) => (b.promised ?? 0) - (a.promised ?? 0) || (b.realized ?? 0) - (a.realized ?? 0));
}

/**
 * The owner's minutes a day (0175): the steps that fit in them, in profit-per-minute order, and the rest for later.
 * No minutes said: every step fits. Dead stock (cash, not profit) is never counted.
 */
export function fitDay(steps, minutes) {
  const real = steps.filter((x) => x.key !== 'dead');
  if (!(Number(minutes) > 0)) return { fits: real.map((x) => x.key), used: real.reduce((t, x) => t + x.minutes, 0), budget: null };
  // Discrete steps cannot be split. Compare feasible combinations within the
  // owner's time using the same first-month estimates as the displayed ranking.
  const budget = Number(minutes);
  const limit = Math.min(Math.floor(budget), real.reduce((sum, step) => sum + step.minutes, 0));
  const options = Array.from({ length: limit + 1 }, () => ({ value: 0, used: 0, fits: [] }));
  for (const step of real) {
    for (let t = limit; t >= step.minutes; t--) {
      const prior = options[t - step.minutes];
      const value = prior.value + step.monthly + step.once;
      const used = prior.used + step.minutes;
      if (value > options[t].value || (value === options[t].value && used < options[t].used)) {
        options[t] = { value, used, fits: [...prior.fits, step.key] };
      }
    }
  }
  return { fits: options[limit].fits, used: options[limit].used, budget };
}
export const minutesText = (m) => `حدود ${intFmt.format(m)} دقیقه`;

// Prefer an already expressed buying intention while the active revenue target is
// behind schedule. The recorded conversion rate describes the store's history.
export function revenueFollowUp(path, levers) {
  if (!path || path.shortfall <= 0) return null;
  const candidates = levers.filter(l => ['inquiries', 'carts', 'preorders'].includes(l.key)
    && l.basis === 'observed' && Number(l.people) > 0 && (Number(l.monthly) > 0 || Number(l.once) > 0)
    && Number(l.rate) > 0 && Number(l.rate) <= 1);
  const [best] = candidates.sort((a, b) => Number(b.rate) - Number(a.rate) || Number(b.people) - Number(a.people));
  if (!best) return null;
  return { href: TOOLS[best.key].href, label: TOOLS[best.key].label, evidence: why(best),
    reason: 'در میان فرصت‌های خریدِ ثبت‌شده، این مسیر سابقه تبدیل بالاتری دارد. مبلغ فروش پس از ثبت خرید در هدف حساب می‌شود.' };
}
