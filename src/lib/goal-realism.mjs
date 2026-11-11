// «هدف سود» on facts, not hopes: which period (3, 6 or 12 months) the store's own history can carry, and how a
// figure the owner types compares with what the store has actually done. Pure (tests/goal-realism.test.mjs); the
// input is the store's net profit in 30-day buckets (valid invoices only, GR-08), oldest first, from
// modules/goals getGoalHistory. Nothing here invents a number: every verdict names the numbers it stands on (GR-09).
import { toman } from './explain.mjs';

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const decFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 });
const pct = (x) => (x < 0 ? `منفی ${decFmt.format(-x * 100)}٪` : `${decFmt.format(x * 100)}٪`);
const HORIZON_FA = { 1: 'این ماه', 3: '۳ ماهه', 6: '۶ ماهه', 12: 'یک ساله' };
const sum = (a) => a.reduce((s, x) => s + x, 0);
const median = (a) => {
  if (!a.length) return null;
  const s = [...a].sort((x, y) => x - y), m = Math.floor(s.length / 2);
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};

/** separate (non-overlapping) periods the store's history must show before a horizon is «قابل اتکا» */
export const MIN_WINDOWS = 3;

/**
 * What the history says about periods of `months` 30-day buckets: every past window measured exactly as a goal's
 * growth is (its actual net profit against the 90-day run rate just before it, x months), from the first sale on.
 * @param {number[]} buckets net profit per 30 days, oldest first (only buckets since the first sale)
 * @param {number} months
 */
export function pastWindows(buckets, months) {
  const out = [];
  let separate = 0, nextFree = 0;
  // newest first, so the separate periods are the most recent ones
  for (let s = buckets.length - months; s >= 3; s--) {
    const run = (sum(buckets.slice(s - 3, s)) / 3) * months;
    if (run <= 0) continue;                                    // no positive run rate: growth has no meaning
    out.push(sum(buckets.slice(s, s + months)) / run - 1);
    if (separate === 0 || s + months <= nextFree) { separate++; nextFree = s; }
  }
  // count: every rolling window (for the median and range); separate: windows that share no month (independent evidence)
  return { count: out.length, separate, median: median(out), best: out.length ? Math.max(...out) : null, worst: out.length ? Math.min(...out) : null,
    growths: [...out].sort((x, y) => x - y) };   // 0177: every window's growth, for «in N of M periods»
}

/**
 * Each horizon with how far the store's own history can carry it, and the one the app proposes.
 * @param {{ buckets: number[], first_sale: string | null }} h buckets since the first sale, oldest first
 */
export function horizonFacts(h) {
  const b = h.buckets;
  const monthsOfData = b.length;
  const last12 = b.slice(-12);
  const mean = last12.length ? sum(last12) / last12.length : 0;
  const cv = last12.length >= 3 && mean > 0 ? Math.sqrt(sum(last12.map((x) => (x - mean) ** 2)) / last12.length) / mean : null;
  const horizons = [3, 6, 12].map((m) => {
    const w = pastWindows(b, m);
    const level = w.separate >= MIN_WINDOWS ? 'high' : w.separate >= 1 ? 'medium' : 'low';
    const evidence = w.count
      ? `${intFmt.format(w.separate)} دوره ${HORIZON_FA[m]} جدا از هم در سابقه فروشگاه${level === 'high' ? '' : ` (برای اتکا ${intFmt.format(MIN_WINDOWS)} دوره لازم است، یعنی ${intFmt.format(MIN_WINDOWS * m + 3)} ماه فروش)`}؛ رشد معمول ${pct(w.median)}، بهترین ${pct(w.best)}، بدترین ${pct(w.worst)} نسبت به روند پیش از هر دوره`
      : `برای سنجیدن یک دوره ${HORIZON_FA[m]} دست‌کم ${intFmt.format(m + 3)} ماه فروش ثبت‌شده لازم است؛ فروشگاه ${intFmt.format(monthsOfData)} ماه دارد`;
    return { months: m, level, windows: w, evidence };
  });
  // the longest period the history has shown often enough; else the longest it has shown at all; else this month
  const pick = [...horizons].reverse().find((x) => x.level === 'high') ?? [...horizons].reverse().find((x) => x.level === 'medium');
  const recommended = pick?.months ?? 3;                      // never a single month: too short to judge
  const why = pick
    ? `${HORIZON_FA[recommended]}؛ بلندترین دوره‌ای که سابقه فروشگاه ${pick.level === 'high' ? `دست‌کم ${intFmt.format(MIN_WINDOWS)} بار جدا از هم` : 'دست‌کم یک بار'} نشانش داده است.`
    : `۳ ماهه: سابقه فروش (${intFmt.format(monthsOfData)} ماه) هنوز دوره ۳ ماهه کاملی را نشان نداده؛ کوتاه‌ترین دوره را بگیرید و عدد را نزدیک پیشنهاد اپ نگه دارید.`;
  const volatility = cv == null ? null
    : cv > 0.5 ? `سود ماه‌به‌ماه شما زیاد نوسان دارد (ضریب تغییر ${pct(cv)})؛ هدف دوره بلندتر از هدف یک ماه قابل‌اتکاتر است.`
      : cv > 0.25 ? `سود ماه‌به‌ماه شما نوسان متوسطی دارد (ضریب تغییر ${pct(cv)})؛ هدف ۳ ماهه یا بلندتر از هدف یک ماه قابل‌اتکاتر است.`
        : `سود ماه‌به‌ماه شما پایدار است (ضریب تغییر ${pct(cv)}).`;
  return { monthsOfData, cv, horizons, recommended, why, volatility };
}

/**
 * The owner's figure against the facts. `baseline` = the usual profit for the period (90-day run rate x season),
 * `proposed` = baseline + what the app's tools can add (capped); `windows` = pastWindows for this horizon.
 * @param {number} target
 * @param {{ baseline: number, proposed: number | null }} p
 * @param {{ count: number, median: number | null, best: number | null }} windows
 * @returns {{ level: 'below' | 'realistic' | 'stretch' | 'beyond' | 'unproven', tone: 'good' | 'warn' | 'bad', title: string, detail: string } | null}
 */
export function judgeTarget(target, p, windows) {
  const base = Number(p.baseline), prop = p.proposed == null ? null : Number(p.proposed);
  if (!(target > 0) || !(base > 0)) return null;
  const g = target / base - 1;
  const facts = windows.count
    ? ` در سابقه فروشگاه رشد معمول دوره‌های هم‌اندازه ${pct(windows.median)} و بهترینش ${pct(windows.best)} بوده است.` : '';
  if (target < base) {
    return { level: 'below', tone: 'warn', title: 'کمتر از روند معمول',
      detail: `این عدد ${pct(-g)} کمتر از سود معمول همین مدت (${toman(base)}) است؛ با همین روند بدون کار اضافه به آن می‌رسید.${facts}` };
  }
  if (prop != null && target <= prop) {
    return { level: 'realistic', tone: 'good', title: 'واقع‌بینانه',
      detail: `رشد ${pct(g)}: روند معمول (${toman(base)}) به‌اضافه سودی که ابزارهای اپ با شاهد می‌توانند اضافه کنند (تا ${toman(prop)}) آن را می‌پوشاند.${facts}` };
  }
  if (windows.count && windows.best != null && g <= windows.best) {
    return { level: 'stretch', tone: 'warn', title: 'بلندپروازانه، ولی پیش‌تر دیده شده',
      detail: `رشد ${pct(g)} از پیشنهاد اپ (${prop != null ? toman(prop) : '—'}) بیشتر است؛ فروشگاه چنین رشدی را دست‌کم یک بار در دوره‌های هم‌اندازه گذشته داشته است، پس ممکن است ولی کار بیشتری از ابزارهای اپ می‌خواهد.${facts}` };
  }
  if (windows.count) {
    return { level: 'beyond', tone: 'bad', title: 'فراتر از هر چه فروشگاه تا حالا داشته',
      detail: `رشد ${pct(g)} از بهترین رشد دوره‌های هم‌اندازه گذشته فروشگاه (${pct(windows.best)}) بیشتر است. یا عدد را به پیشنهاد اپ (${prop != null ? toman(prop) : '—'}) نزدیک کنید، یا روشن کنید چه چیز تازه‌ای (کالای جدید، شعبه، فروش آنلاین) قرار است این رشد را بسازد.${facts}` };
  }
  return { level: 'unproven', tone: 'warn', title: 'بدون شاهد در سابقه',
    detail: `رشد ${pct(g)} از پیشنهاد اپ (${prop != null ? toman(prop) : '—'}) بیشتر است و سابقه فروشگاه هنوز دوره هم‌اندازه‌ای برای سنجیدنش ندارد.` };
}

/**
 * 0177: three goals instead of one — «قابل اتکا» (the app's proposal: the store's trend + the tools it uses, by their
 * evidence; the default), «محتمل» (the median growth of the store's own past periods of this length) and «بلندپروازانه»
 * (the growth three periods in four stayed under), each with how often the store's history reached it. Only with 3+
 * past periods, and only the ones above the dependable one. Rounded to 100,000 toman. Pure (tested).
 */
export function goalOptions(p, windows) {
  const base = Number(p.baseline), prop = p.proposed == null ? null : Number(p.proposed);
  if (!(base > 0) || prop == null) return [];
  const round = (v) => Math.max(Math.round(v / 100000) * 100000, 100000);
  const out = [];
  // 0189: the committed goal first — the one the app stands behind (reached in 9 of 10 past periods, tools covering
  // the gap 1.5 times); the full plan after it
  const committed = p.committed == null ? null : Number(p.committed);
  if (committed != null && committed > 0) {
    const r = p.committed_reach ?? {};
    out.push({ level: 'committed', title: 'تعهدی', target: committed,
      evidence: (r.reached != null ? `فروشگاه در ${intFmt.format(r.reached)} از ${intFmt.format(r.of)} دوره هم‌اندازه گذشته به چنین سودی رسید؛ ` : 'سابقه کافی هنوز نیست؛ ۱۰٪ زیر روند گرفته شد؛ ')
        + 'ابزارها فقط تا جایی که ۱٫۵ برابر فاصله را بپوشانند حساب شده‌اند. اپ پشت این عدد می‌ایستد.' });
  }
  if (committed == null || prop > committed) {
    out.push({ level: 'reliable', title: committed == null ? 'قابل اتکا' : 'برنامه کامل', target: prop,
      evidence: 'روند خود فروشگاه به‌اضافه همه ابزارهایی که به کار می‌برید، به اندازه شاهدشان. با اجرای کامل برنامه.' });
  }
  const g = windows?.growths ?? [];
  if (g.length < 3) return out;
  const reached = (growth) => g.filter((x) => x >= growth - 1e-9).length;
  const q = (f) => g[Math.min(g.length - 1, Math.max(0, Math.round(f * (g.length - 1))))];
  for (const [level, title, growth] of [['likely', 'محتمل', q(0.5)], ['stretch', 'بلندپروازانه', q(0.75)]]) {
    const target = round(base * (1 + growth));
    if (target <= out[out.length - 1].target) continue;
    out.push({ level, title, target, evidence: `فروشگاه در ${intFmt.format(reached(growth))} از ${intFmt.format(g.length)} بازه هم‌اندازه گذشته به این رشد (${pct(growth)}) یا بیشتر رسیده است.` });
  }
  return out;
}
