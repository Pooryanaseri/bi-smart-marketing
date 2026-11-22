const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const decFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 2 });
const pctFmt = new Intl.NumberFormat('fa-IR', { style: 'percent', maximumFractionDigits: 0 });
const dateFmt = new Intl.DateTimeFormat('fa-IR-u-ca-persian', { year: 'numeric', month: 'long', day: 'numeric', timeZone: 'Asia/Tehran' });

const toNum = (v: number | string | null | undefined) => (v === null || v === undefined ? null : Number(v));

export function faInt(v: number | string | null | undefined): string {
  const n = toNum(v);
  return n === null || Number.isNaN(n) ? '—' : intFmt.format(n);
}

export function faDec(v: number | string | null | undefined): string {
  const n = toNum(v);
  return n === null || Number.isNaN(n) ? '—' : decFmt.format(n);
}

/**
 * A signed Persian number that keeps its sign on the left of the digits inside RTL text: the number is
 * a left-to-right isolate (LRI … PDI), so a bare "+" or a "−" cannot drift to the other side.
 */
export function faSigned(v: number | string | null | undefined, suffix = ''): string {
  const n = toNum(v);
  if (n === null || Number.isNaN(n)) return '—';
  return `\u2066${n > 0 ? '+' : ''}${decFmt.format(n)}${suffix}\u2069`;
}

export function faPct(v: number | string | null | undefined): string {
  const n = toNum(v);
  return n === null || Number.isNaN(n) ? '—' : pctFmt.format(n);
}

export function faRiskScore(v: number | string | null | undefined): string {
  const n = toNum(v);
  return n === null || !Number.isFinite(n) ? '—' : `${intFmt.format(n * 100)} از ۱۰۰`;
}

/** Amounts are stored in Toman. */
export function faToman(v: number | string | null | undefined): string {
  const n = toNum(v);
  if (n === null || Number.isNaN(n)) return '—';
  // A leading minus is easy to misread in RTL text; say it in words.
  return n < 0 ? `منفی ${intFmt.format(-n)} تومان` : `${intFmt.format(n)} تومان`;
}

/** Compact Toman: ۴۵٫۱ میلیون تومان */
export function faTomanCompact(v: number | string | null | undefined): string {
  const n = toNum(v);
  if (n === null || Number.isNaN(n)) return '—';
  if (n < 0) return `منفی ${faTomanCompact(-n)}`;
  if (Math.abs(n) >= 1e9) return `${decFmt.format(Math.round(n / 1e8) / 10)} میلیارد تومان`;
  if (Math.abs(n) >= 1e6) return `${decFmt.format(Math.round(n / 1e5) / 10)} میلیون تومان`;
  return faToman(n);
}

export function faDate(v: Date | string | null | undefined): string {
  if (!v) return '—';
  const d = typeof v === 'string' ? new Date(v.length === 10 ? `${v}T12:00:00Z` : v) : v;
  return Number.isNaN(d.getTime()) ? '—' : dateFmt.format(d);
}

const dateTimeFmt = new Intl.DateTimeFormat('fa-IR-u-ca-persian', {
  year: 'numeric', month: 'long', day: 'numeric', hour: '2-digit', minute: '2-digit', timeZone: 'Asia/Tehran',
});

/** Jalali date + Tehran time, e.g. «۱۳ مهر ۱۴۰۵، ۲۰:۴۵». */
export function faDateTime(v: Date | string | null | undefined): string {
  if (!v) return '—';
  const d = typeof v === 'string' ? new Date(v) : v;
  return Number.isNaN(d.getTime()) ? '—' : dateTimeFmt.format(d);
}
