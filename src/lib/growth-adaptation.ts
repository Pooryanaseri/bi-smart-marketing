import { barriers, plusDays } from './coaching.mjs';
import type { Journal, Plan } from '../modules/coaching';

type Step = {
  confidence?: number;
  day: string;
  barrier: string;
  strategy?: string;
  result?: string;
  session?: boolean;
};
type Cycle = {
  started: string;
  due: string;
  closed: string;
  same: boolean;
  simple: boolean;
  clean: boolean;
  target: number;
  done: number;
  threshold: number;
  profitMetric: boolean;
  startDay: string;
  endDay: string;
  base: number;
  end: number;
  baseProfit: number;
  endProfit: number;
  cost: number;
  minutes: number;
  rate: number;
  decision: string;
  outcome: string;
  checks: Step[];
};
type Week = { identified?: number; days: number; n: number; sales: number; profit: number | null };
export type Signals = {
  volumeRatio?: number | null;
  records: Cycle[];
  nowWeek?: Week | null;
  priorWeek?: Week | null;
  products: number;
  priceMove: number | null;
};
export const strategies: Record<string, string> = {
  split: 'تقسیم کار به یک نوبت کوتاه',
  practice: 'تمرین و بازبینی روش',
  delegate: 'تعیین مسئول و حذف کار موازی',
  priority: 'بازبینی اولویت و دلیل اقدام',
  free: 'آزمایش بدون هزینه',
  source: 'کنترل موجودی و جایگزین',
  verify: 'کنترل داده و فرض فروش',
  switch: 'تغییر روش با حفظ شاخص',
  permission: 'بازبینی رضایت مخاطب',
  manual: 'راهکار شخصی',
};
const approaches: Record<string, string[]> = {
  time: ['split', 'delegate'],
  staff: ['delegate', 'split'],
  money: ['free', 'priority'],
  worry: ['permission', 'practice'],
  motivation: ['priority', 'split'],
  skills: ['practice', 'split'],
  clarity: ['practice', 'verify'],
  stock: ['source', 'verify'],
  fit: ['switch', 'verify'],
  other: ['verify', 'priority'],
};
const actions: Record<string, string> = {
  split: 'در اولین فرصت کوتاه امروز یک بخش کوچک را جدا می‌کنم و زمان واقعی آن را می‌سنجم.',
  practice: 'امروز یک بار روش را در نقش مشتری تمرین می‌کنم و پیش از اجرا یک ایراد مشخص را اصلاح می‌کنم.',
  delegate: 'امروز یک مسئول مشخص می‌کنم و پیش از اجرا یک وظیفه هم‌زمان را جابه‌جا می‌کنم.',
  priority: 'امروز ارتباط اقدام با هدف فروشگاه را بررسی می‌کنم و یک کار کم‌اثر را کنار می‌گذارم.',
  free: 'امروز یک نسخه بدون خرید، تبلیغ پولی و تخفیف طراحی می‌کنم و هزینه را دوباره می‌سنجم.',
  source: 'امروز موجودی کالای موردنظر و یک جایگزین سودآور را پیش از پیشنهاد کنترل می‌کنم.',
  verify: 'امروز فاکتورها، برگشت‌ها و یک فرض برنامه را با ثبت صندوق تطبیق می‌دهم.',
  switch:
    'امروز یک روش دیگر را با همان شاخص و سقف هزینه طراحی می‌کنم و قبل از تغییر، نتیجه فعلی را ثبت می‌کنم.',
  permission: 'امروز فهرست رضایت‌ها و متن اجازه گرفتن را بازبینی می‌کنم. بدون رضایت ارتباط نمی‌گیرم.',
};
const fa = (n: number) => Math.round(n).toLocaleString('fa-IR');
const age = (a: string, b: string) => (Date.parse(a) - Date.parse(b)) / 86400000;
const valid = (s: string) =>
  /^\d{4}-\d{2}-\d{2}$/.test(s) && Number.isFinite(Date.parse(s)) && plusDays(s, 0) === s;
const weight = (d: number) => 2 ** (-d / 90);

export function marketSignals(x: Signals) {
  const a = x.nowWeek,
    b = x.priorWeek;
  const comparable =
    a &&
    b &&
    Math.min(a.n, b.n) >= 10 &&
    Math.min(a.days, b.days) >= 4 &&
    Math.abs(a.days - b.days) <= 1 &&
    b.sales > 0 &&
    a.sales > 0;
  const price =
    x.products >= 3 && x.priceMove != null && Number.isFinite(x.priceMove) && Math.abs(x.priceMove) >= 0.08;
  const notes: string[] = [];
  let change = '';
  if (comparable) {
    const traffic = a.n / b.n,
      basket = a.sales / b.sales / traffic;
    if (a.profit != null && b.profit != null && b.profit > 0 && a.profit <= 0.8 * b.profit) {
      change = 'margin';
      notes.push(
        'سود دو هفته کامل از ' +
          fa(b.profit) +
          ' به ' +
          fa(a.profit) +
          ' تومان رسید. بهای خرید و تخفیف‌ها را کنترل کن.',
      );
    }
    if (traffic <= 0.8) {
      change ||= 'orders';
      notes.push(
        'تعداد فاکتور از ' + fa(b.n) + ' به ' + fa(a.n) + ' رسید. تعطیلی و بازگشت مشتری را جدا بررسی کن.',
      );
    }
    if (basket <= 0.8) {
      change ||= 'basket';
      notes.push(
        'میانگین فاکتور حدود ' +
          fa(100 * (1 - basket)) +
          '٪ پایین آمده است. ترکیب کالا و موجودی را بررسی کن.',
      );
    }
    const ratio = x.volumeRatio;
    const valid = ratio != null && Number.isFinite(ratio) && ratio >= 0;
    if (valid)
      notes.push(
        'تغییر حجم کالاهای مشترک با قیمت ثابت هفته قبل ' +
          fa((ratio - 1) * 100) +
          '٪ است. مقایسه فقط برای اقلام مشترک با پوشش حداقل ۷۰٪ ارزش اقلام هر هفته است.',
      );
    if (
      a.sales > b.sales &&
      (traffic < 1 || (a.profit != null && b.profit != null && a.profit <= b.profit) || (valid && ratio <= 1))
    ) {
      change ||= 'nominal';
      notes.push(
        'مبلغ فروش بالاتر رفته اما ' +
          [
            traffic < 1 ? 'تعداد فاکتور کمتر شده' : '',
            a.profit != null && b.profit != null && a.profit <= b.profit ? 'سود افزایش نیافته' : '',
            valid && ratio <= 1 ? 'حجم اقلام مشترک رشد نکرده' : '',
          ]
            .filter(Boolean)
            .join(' و ') +
          '. تغییر قیمت و ترکیب کالا را جدا بررسی کن.',
      );
    }
  }
  if (a && a.n >= 10 && a.identified != null && a.identified >= 0 && a.identified / a.n < 0.6) {
    change = 'identity';
    notes.unshift(
      'فقط ' +
        fa(a.identified) +
        ' فاکتور از ' +
        fa(a.n) +
        ' فاکتور هفته به مشتری وصل است. برای رسیدن به ۶۰٪ در همین مجموعه، ' +
        fa(Math.ceil(0.6 * a.n) - a.identified) +
        ' فاکتور دیگر باید قابل شناسایی باشد. مشتری ساختگی ثبت نکن.',
    );
  }
  if (price) {
    change ||= 'prices';
    notes.push(
      'میانه تغییر قیمت رقبا برای ' +
        fa(x.products) +
        ' کالای مشترک موجود، ' +
        fa(100 * Math.abs(x.priceMove!)) +
        '٪ ' +
        (x.priceMove! < 0 ? 'کاهش' : 'افزایش') +
        ' بود. پیش از تغییر قیمت، شرایط فروش را مقایسه کن.',
    );
  }
  return { change, notes, comparable: !!comparable };
}

// Compare only fully observed independent windows. An owner stop always outranks a past win.
export function experience(rows: Cycle[], day: string) {
  let trials = 0,
    wins = 0,
    total = 0,
    positive = 0,
    excluded = 0,
    latest = '',
    losing = 0,
    settled = false;
  const used: { start: string; end: string }[] = [];
  const minutes: number[] = [];
  for (const r of rows) {
    if (!r.same || !r.simple || !valid(r.closed) || r.closed > day || age(day, r.closed) > 364) continue;
    const first = !settled;
    settled = true;
    if (first && r.decision === 'stop') latest = 'stop';
    if (first && r.decision === 'adapt') latest = 'adapt';
    if (
      !r.clean ||
      !valid(r.started) ||
      !valid(r.due) ||
      !valid(r.startDay) ||
      !valid(r.endDay) ||
      r.closed <= r.due ||
      r.startDay !== plusDays(r.started, -1) ||
      r.endDay !== r.due ||
      age(r.due, r.started) < 6 ||
      ![
        r.target,
        r.done,
        r.threshold,
        r.base,
        r.end,
        r.baseProfit,
        r.endProfit,
        r.cost,
        r.minutes,
        r.rate,
      ].every(Number.isFinite) ||
      r.target <= 0 ||
      r.threshold <= 0 ||
      r.done !== r.target ||
      Math.min(r.cost, r.minutes, r.rate) < 0 ||
      !['met', 'miss', 'partial'].includes(r.outcome)
    ) {
      excluded++;
      continue;
    }
    const start = plusDays(r.started, -7);
    if (used.some((v) => start <= v.end && r.due >= v.start)) {
      excluded++;
      continue;
    }
    const net = r.endProfit - r.baseProfit - r.cost - r.minutes * r.rate;
    const met = (r.profitMetric ? r.baseProfit + net : r.end) >= r.threshold;
    if ((r.outcome === 'met') !== met) {
      excluded++;
      continue;
    }
    used.push({ start, end: r.due });
    const w = weight(age(day, r.closed));
    trials++;
    total += w;
    if (first && !latest) latest = net < 0 ? 'loss' : met ? 'met' : 'miss';
    if (net < 0 || !met) losing++;
    if (net > 0 && met && r.decision === 'repeat') {
      positive += w;
      wins++;
      if (r.minutes > 0) minutes.push(r.minutes / r.done);
    }
  }
  const strong = trials >= 3 && wins >= 3 && total >= 1.5 && positive / total >= 0.7 && latest === 'met';
  const slow =
    latest === 'loss' || latest === 'stop' || latest === 'adapt' || (latest === 'miss' && losing >= 2);
  const per =
    strong && minutes.length >= 3 ? minutes.sort((a, b) => a - b)[Math.floor(minutes.length / 2)] : 0;
  return { trials, wins, excluded, latest, strong, slow, per };
}

export function patterns(records: Cycle[], a: Plan | null, day: string) {
  const current: Step[] = (a?.checks ?? [])
    .filter((c) => !c.automatic)
    .map((c) => ({
      day: c.day,
      barrier: c.barrier,
      session: !!c.session,
      strategy: c.session?.strategy,
      result: c.session?.previous,
      confidence: c.session?.confidence,
    }));
  const counts = new Map<string, number>(),
    seen = new Set<string>();
  const outcomes = new Map<string, { n: number; credit: number; total: number }>();
  let high = 0,
    incomplete = 0;
  const dates = new Set<string>();
  let stuck = 0,
    finished = 0;
  for (const batch of [current, ...records.map((r) => r.checks ?? [])]) {
    const entries = batch.filter((c) => valid(c.day) && c.day <= day && age(day, c.day) < 365);
    const sessions = entries.filter((c) => c.session);
    for (const c of entries) {
      if (seen.has(c.day) || !Object.hasOwn(barriers, c.barrier)) continue;
      seen.add(c.day);
      if (c.barrier !== 'none') counts.set(c.barrier, (counts.get(c.barrier) ?? 0) + 1);
    }
    for (let i = 0; i + 1 < sessions.length; i++) {
      const now = sessions[i],
        prior = sessions[i + 1];
      if (prior.day >= now.day || !['done', 'part', 'blocked'].includes(now.result ?? '')) continue;
      if (dates.has(now.day)) continue;
      dates.add(now.day);
      if (age(day, now.day) < 90 && (prior.confidence ?? 0) >= 8 && (prior.confidence ?? 0) <= 10) {
        high++;
        if (now.result !== 'done') incomplete++;
      }
      if (now.result === 'blocked' && age(day, now.day) < 90) stuck++;
      if (now.result === 'done') finished++;
      if (
        !prior.strategy ||
        !Object.hasOwn(approaches, prior.barrier) ||
        !approaches[prior.barrier]?.includes(prior.strategy)
      )
        continue;
      const key = prior.barrier + ':' + prior.strategy;
      const item = outcomes.get(key) ?? { n: 0, credit: 0, total: 0 };
      const w = weight(age(day, now.day));
      item.n++;
      item.total += w;
      if (now.result === 'done') item.credit += w;
      outcomes.set(key, item);
    }
  }
  const dominant = [...counts].sort((a, b) => b[1] - a[1])[0];
  const recent = current[0]?.barrier;
  const barrier =
    recent && Object.hasOwn(approaches, recent)
      ? recent
      : !recent &&
          dominant &&
          dominant[1] >= 3 &&
          records.some((r) => age(day, r.closed) <= 90 && r.checks?.some((c) => c.barrier === dominant[0]))
        ? dominant[0]
        : '';
  const options = Object.hasOwn(approaches, barrier) ? approaches[barrier] : [];
  function score(k: string) {
    const o = outcomes.get(barrier + ':' + k);
    return o && o.n >= 3 ? (1 + o.credit) / (2 + o.total) : 0.5;
  }
  const choice = [...options].sort((x, y) => score(y) - score(x))[0];
  const evidence = outcomes.get(barrier + ':' + choice);
  return {
    barrier,
    explicit: !!recent,
    days: counts.get(barrier) ?? 0,
    choice,
    stuck,
    finished,
    high,
    incomplete,
    smaller: high >= 3 && incomplete / high >= 2 / 3,
    examples: evidence?.n ?? 0,
    switched: !!choice && choice !== options[0],
  };
}

export function adapt(x: Signals, j: Journal, day: string, current: boolean) {
  const a = j.active,
    market = marketSignals(x);
  const history = experience(x.records, day),
    behavior = patterns(x.records, a, day);
  const notes: string[] = [];
  if (current) notes.push(...market.notes);
  const barrier = behavior.barrier;
  if (barrier) {
    notes.push(
      (behavior.explicit ? 'مانع گزارش‌شده' : 'احتمال قابل اصلاح بر اساس سابقه') +
        ' · ' +
        barriers[barrier][0] +
        (behavior.days ? ' در ' + fa(behavior.days) + ' روز متفاوت' : '') +
        '. این برداشت را در قرار بعدی می‌توانی اصلاح کنی.',
    );
    if (behavior.examples >= 3)
      notes.push(
        'برای این مانع ' +
          fa(behavior.examples) +
          ' نتیجه پیگیری از همین شیوه ثبت شده است. وزن تجربه‌های جدیدتر بیشتر است.',
      );
    if (behavior.switched)
      notes.push('با توجه به نتیجه قرارهای قبلی، روش دوم را برای یک آزمایش کوچک بررسی کن.');
  }
  if (behavior.smaller)
    notes.push(
      'در ۹۰ روز گذشته از ' +
        fa(behavior.high) +
        ' قرار با اطمینان ۸ یا بیشتر، ' +
        fa(behavior.incomplete) +
        ' مورد کامل نشد. برای برآورد واقع‌بینانه‌تر، ابتدا یک گام و زمان واقعی آن را ثبت کن.',
    );
  if (behavior.stuck >= 2)
    notes.push(
      'در ' +
        fa(behavior.stuck) +
        ' پیگیری، شروع نشدن کار گزارش شده است. قبل از نسبت دادن علت، زمان، روش و منابع را بررسی کن.',
    );
  if (history.trials || history.excluded)
    notes.push(
      'از ' +
        fa(history.trials) +
        ' دوره مستقل همین روش، ' +
        fa(history.wins) +
        ' دوره همراه با تحقق هدف، بهبود سود پس از هزینه و تصمیم ادامه بود. ' +
        fa(history.excluded) +
        ' دوره کنار گذاشته شد. این مقایسه علت تغییر را ثابت نمی‌کند.',
    );
  if (history.strong && !market.change)
    notes.push('سابقه از یک تکرار محدود پشتیبانی می‌کند. افزایش حجم به بررسی دوباره نیاز دارد.');
  if (history.slow)
    notes.push(
      history.latest === 'stop'
        ? 'آخرین تصمیم درباره این روش توقف بود.'
        : 'نتایج یا تصمیم قبلی از ادامه بدون اصلاح پشتیبانی نمی‌کند.',
    );
  const paused =
    a?.counter === 'contacts' || a?.counter === 'addons' ? j.profile.memory?.[a.counter]?.pause : undefined;
  if (paused) notes.push('روش در حافظه فروشگاه متوقف است. پیش از اجرا دلیل توقف را بازبینی کن.');
  const change = current ? market.change : '';
  const freeze = !!paused || history.slow;
  const strategy = freeze
    ? 'switch'
    : change
      ? 'verify'
      : behavior.choice ||
        (behavior.smaller ? 'split' : !behavior.explicit && behavior.stuck >= 2 ? 'verify' : '');
  const step =
    change === 'identity'
      ? 'امروز در اولین فروش با رضایت خریدار، مشتری درست را به فاکتور وصل می‌کنم و هفته بعد پوشش را می‌سنجم.'
      : change === 'nominal'
        ? 'مقدار فروش اقلام یکسان، بهای جایگزینی و برای فروش اعتباری هزینه تأمین پول و وصول را بررسی می‌کنم.'
        : change === 'orders'
          ? 'امروز ابتدا ساعات فعالیت و تعداد خریداران برگشتی را با هفته قبل مقایسه می‌کنم.'
          : change === 'basket'
            ? 'امروز سه فاکتور هم‌گروه را از نظر ترکیب کالا و تخفیف مقایسه می‌کنم.'
            : change === 'margin'
              ? 'امروز بهای خرید و تخفیف فاکتورهای کم‌سود را پیش از ادامه بررسی می‌کنم.'
              : change === 'prices'
                ? 'امروز قیمت کالاهای یکسان را با توجه به موجودی، هزینه و شیوه پرداخت بررسی می‌کنم.'
                : '';
  const draft = freeze ? actions.switch : step || actions[strategy] || '';
  const proceed = !freeze && !change && ['split', 'delegate'].includes(strategy);
  const investigate = !!draft && !proceed;
  const next = freeze
    ? 'روش جایگزین را با همان شاخص مقایسه کن. تا بازبینی، حجم را افزایش نده.'
    : change
      ? 'پس از کنترل داده‌ها، فقط یک متغیر را تغییر بده و فردا همان شاخص را دوباره بررسی کن.'
      : barrier
        ? barriers[barrier][1]
        : behavior.smaller
          ? 'پیگیری بعدی را به یک گام قابل اندازه‌گیری محدود کن.'
          : '';
  return {
    notes,
    barrier,
    strategy,
    draft,
    next,
    change,
    freeze,
    investigate,
    smaller: behavior.smaller,
    per: history.per,
    repeat: behavior.days >= 3 && !!barrier,
  };
}
