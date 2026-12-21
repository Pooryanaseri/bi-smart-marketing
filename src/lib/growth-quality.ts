import type { Journal, Past } from '../modules/coaching';
import { initiatives, type Option } from './growth-board.ts';
import { identity, outcome, matureReview } from './growth-outcome.ts';
import { reviewAdvice } from './growth-review.ts';
import { plusDays } from './coaching.mjs';

const fa = (n: number) => Math.round(n).toLocaleString('fa-IR');
const labels: Record<string, string> = {
  contacts: 'تماس',
  addons: 'فروش مکمل',
  daily: 'برنامه روز',
  sms: 'پیام',
  buy: 'تأمین',
  ...Object.fromEntries(Object.entries(initiatives).map(([k, v]) => [k, v[0]])),
};
function name(a: Past) {
  const f = a.forecastRecord!;
  return (
    (f.week ? 'هفته' : 'روز') +
    ' · ' +
    f.keys.map((k) => labels[k] ?? k).join(' و ') +
    ' · ' +
    (f.source === 'owner' ? 'فرض مدیر' : f.source === 'mixed' ? 'ترکیبی' : 'کیمیا')
  );
}
type Point = {
  win: boolean;
  label: string;
  salesError: number;
  netError: number;
  gap: number;
  profitGap: number;
  net: number;
  method: string;
  keys: string[];
  week: boolean;
};
function summarize(rows: Point[]) {
  const total = (fn: (v: Point) => number) => rows.reduce((s, v) => s + fn(v), 0);
  const n = rows.length,
    wins = total((x) => Number(x.win));
  const avg = (fn: (v: Point) => number) => (n ? total(fn) / n : null);
  const salesError = avg((x) => Math.abs(x.salesError)),
    netError = avg((x) => Math.abs(x.netError));
  const biasSales = avg((x) => x.salesError),
    biasNet = avg((x) => x.netError);
  const salesGain = total((x) => x.gap),
    profitGain = total((x) => x.profitGap);
  const rate = n ? (wins * 100) / n : null;
  const message = n
    ? fa(wins) +
      ' موفق از ' +
      fa(n) +
      ' دوره قابل سنجش' +
      (n >= 5 ? ' (' + fa(rate!) + '٪)' : ' · نمونه برای اعلام نرخ کم است') +
      ' با میانگین قدرمطلق خطای درآمد ' +
      fa(salesError!) +
      ' و سود ' +
      fa(netError!) +
      ' تومان. میانگین پیش‌بینی منهای عملکرد به ترتیب ' +
      fa(biasSales!) +
      ' و ' +
      fa(biasNet!) +
      ' تومان. تغییر فاصله تا سهم هدف، درآمد ' +
      fa(salesGain) +
      ' و سود ' +
      fa(profitGain) +
      ' تومان.'
    : 'هنوز دوره قابل سنجشی نداریم.';
  return { n, wins, rate, biasSales, biasNet, salesError, netError, salesGain, profitGain, message };
}
export function quality(j: Pick<Journal, 'history' | 'outcomeHistory'>, today: string) {
  const past = (j.outcomeHistory ?? j.history).filter(
    (a) =>
      a.closed >= plusDays(today, -179) &&
      a.closed <= today &&
      (a.forecastRecord || a.portfolio || a.assignment),
  );
  const recent: Point[] = [],
    previous: Point[] = [],
    used: Past[] = [];
  const refused = new Map<string, string>(),
    combos = new Set<string>(),
    pause = new Set<string>(),
    limited = new Set<string>();
  const exclusions = new Map<string, number>();
  const exclude = (reason: string) => exclusions.set(reason, (exclusions.get(reason) ?? 0) + 1);
  for (const a of past) {
    const r = a.review,
      f = a.forecastRecord,
      score = outcome(a, r),
      fresh = a.closed >= plusDays(today, -89);
    const rows = a.portfolio?.rows ?? [];
    const method = rows.map(identity).sort().join('|');
    if (fresh && rows.length) {
      const advice = reviewAdvice(a, r);
      const loss =
        (advice.final && advice.study.profitDown) ||
        (advice.change != null && advice.change < 0) ||
        r.impact?.status === 'loss' ||
        ('net' in score && score.net < 0);
      if (rows.length > 1 && (loss || r.decision !== 'repeat')) combos.add(method);
      for (const o of rows) {
        const c = r.components?.find((x) => x.key === o.key);
        const decision = c?.decision ?? r.decision;
        const reason =
          decision === 'stop'
            ? 'توقف به درخواست مدیر'
            : decision === 'adapt'
              ? 'روش قبلی باید تغییر کند'
              : (c?.net != null && c.net <= 0) || (rows.length === 1 && loss)
                ? 'نتیجه اقتصادی قبلی مثبت نبود'
                : '';
        if (reason) {
          refused.set(identity(o), reason);
          if (o.key === 'daily') {
            const hasCall = o.title.includes('تماس'),
              hasAddon = o.title.includes('مکمل');
            if (hasCall && hasAddon) limited.add('bundle');
            else if (hasCall || hasAddon) pause.add(hasCall ? 'contacts' : 'addons');
          }
        }
      }
    }
    if (!f || !('actual' in score)) {
      exclude(score.reason);
      continue;
    }
    if (!r.result?.pace || !matureReview(a.due, a.closed)) {
      exclude('مرور زودهنگام یا هدف نامعلوم');
      continue;
    }
    if (used.some((h) => a.started <= h.due && h.started <= a.due)) {
      exclude('بازه تکراری یا هم‌پوشان');
      continue;
    }
    used.push(a);
    (fresh ? recent : previous).push({
      win: score.win,
      label: name(a),
      salesError: f.sales - score.actual,
      netError: f.net - score.net,
      gap: f.gap > 0 ? f.gap - score.residual : 0,
      profitGap: f.profitGap > 0 ? f.profitGap - score.profitResidual : 0,
      net: score.net,
      method,
      keys: f.keys,
      week: f.week,
    });
  }
  const byLabel = [...new Set(recent.map((x) => x.label))].map((label) => {
    const rows = recent.filter((v) => v.label === label);
    return { label, ...summarize(rows) };
  });
  const decisions: string[] = [];
  for (const id of new Set(recent.map((x) => x.method || x.label))) {
    const rows = recent.filter((x) => (x.method || x.label) === id).slice(0, 5);
    const x = rows[0],
      bad = rows.length >= 3 && rows.slice(0, 3).every((v) => !v.win && (v.netError > 0 || v.salesError > 0));
    if (!bad) continue;
    if (x.week) {
      if (x.keys.length === 1) refused.set(id, 'سه بار بیش‌برآورد ناموفق در این روش');
      else combos.add(id);
    } else if (x.keys.length === 1) {
      if (rows.slice(0, 3).every((v) => v.net <= 0)) pause.add(x.keys[0]);
      else limited.add(x.keys[0]);
    } else limited.add('bundle');
    decisions.push(
      x.label +
        ' · سه بار بیش‌برآورد همراه با عدم موفقیت. ' +
        (x.week || pause.has(x.keys[0])
          ? 'تکرار این روش فعلاً متوقف است.'
          : x.keys.length === 1
            ? 'فقط یک مورد آزمایشی.'
            : 'ترکیب متوقف است. موارد را جدا بسنج.'),
    );
  }
  const now = summarize(recent),
    before = summarize(previous);
  const comparable = now.n >= 5 && before.n >= 5;
  const trend = comparable
    ? 'تغییر نرخ موفقیت نسبت به ۹۰ روز قبل ' +
      fa(now.rate! - before.rate!) +
      ' واحد درصد. تغییر خطای مطلق درآمد ' +
      fa(now.salesError! - before.salesError!) +
      ' و سود ' +
      fa(now.netError! - before.netError!) +
      ' تومان. تغییر ترکیب روش‌ها هم می‌تواند مؤثر باشد.'
    : 'برای مقایسه با سه ماه قبل، در هر بازه حداقل پنج دوره مستقل لازم است.';
  const summary = '۹۰ روز اخیر · ' + now.message + ' ' + trend + ' ' + decisions.join(' ');
  return {
    now,
    before,
    trend,
    summary,
    decisions,
    byLabel,
    refused,
    combos,
    pause,
    limited,
    excluded: [...exclusions].map(([reason, n]) => reason + ' · ' + fa(n)),
  };
}
export function forecastText(a: Past) {
  const f = a.forecastRecord;
  if (!f) return '';
  const comparison = outcome(a, a.review);
  if (!('actual' in comparison)) return 'خارج از امتیازدهی · ' + comparison.reason;
  const r = comparison;
  return (
    (r.win
      ? 'برآورد برنامه تأمین شد. '
      : r.over
        ? 'زمان یا هزینه از برنامه بیشتر شد. '
        : r.negative
          ? 'سود نسبت به هفته قبل افت کرد یا نتیجه یکی از اجزا مثبت نبود. '
          : 'برآورد برنامه تأمین نشد. ') +
    'درآمد اضافه، برآورد ' +
    fa(f.sales) +
    ' و مشاهده نسبت به مبنا ' +
    fa(r.actual) +
    ' تومان. سود اقتصادی اضافه، برآورد ' +
    fa(f.net) +
    ' و مشاهده ' +
    fa(r.net) +
    ' تومان.' +
    (f.gap ? ' کسری درآمد از ' + fa(f.gap) + ' به ' + fa(r.residual) + ' تومان رسید.' : '') +
    (f.profitGap ? ' کسری سود از ' + fa(f.profitGap) + ' به ' + fa(r.profitResidual) + ' تومان رسید.' : '')
  );
}
export function refusal(q: ReturnType<typeof quality>, row: Pick<Option, 'key' | 'title'>) {
  return (
    q.refused.get(identity(row)) || q.refused.get(identity({ key: row.key, title: labels[row.key] ?? '' }))
  );
}
