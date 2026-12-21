import type { Plan, Past } from '../modules/coaching';
import { readFields, decisions } from './coaching.mjs';
import { toLatinDigits } from './digits.mjs';
import { work } from './growth-target.ts';
export const measurements = {
  before: 'سود گروه اجرا پیش از اقدام',
  after: 'سود گروه اجرا پس از اقدام',
  prior: 'سود گروه مقایسه پیش از اقدام',
  control: 'سود گروه مقایسه پس از اقدام',
  cash: 'هزینه مستقیم همین اقدام',
  minutes: 'دقایق اضافه همین اقدام',
};
export type Component = {
  key: string;
  title: string;
  decision: string;
  complete: boolean;
  proof: string;
  data?: Record<keyof typeof measurements, number>;
  net?: number;
  checked?: number;
  randomized?: boolean;
  minimum?: number;
  interval?: [number,number];
  issue?: string;
};
export function parts(a: Plan) {
  return (
    a.portfolio?.rows.map((r) => ({ key: r.key, title: r.title })) ??
    a.bundle?.map((l) => ({ key: l.key, title: work[l.key].title })) ??
    []
  );
}
export function componentReview(a: Plan, form: FormData, through: string) {
  const { key, text, integer } = readFields(form);
  const seen = new Set<string>();
  return parts(a).map(({ key: id, title }, i): Component => {
    const prefix = 'part_' + id + '_';
    const complete = a.portfolio
      ? text(prefix + 'done') === 'yes'
      : (a.progress?.[i] ?? 0) >= a.bundle![i].count;
    const proof = text(prefix + 'proof', 160);
    const row: Component = {
      key: id,
      title,
      complete,
      proof,
      decision: text('decision_' + id) ? key('decision_' + id, decisions) : key('decision', decisions),
    };
    const entries = Object.keys(measurements) as (keyof typeof measurements)[];
    if (!entries.some((k) => text(prefix + k)) && text(prefix + 'confirm') !== 'yes') return row;
    if (
      !complete ||
      a.due >= through ||
      text('disrupted', 200) ||
      text(prefix + 'confirm') !== 'yes' ||
      proof.length < 8
    )
      throw new Error('مقایسه مستقل به اجرای کامل، پایان دوره، شرح گروه‌ها و تأیید شرایط پایدار نیاز دارد.');
    const marker = proof
      .normalize('NFKC')
      .replace(/ي/g, 'ی')
      .replace(/ك/g, 'ک')
      .replace(/[^\p{L}]/gu, '');
    if (marker.length < 6 || seen.has(marker)) throw new Error('برای هر اقدام یک گروه مقایسه مجزا معرفی کن.');
    seen.add(marker);
    const data = {} as NonNullable<Component['data']>;
    for (const k of entries) {
      if (k === 'minutes' || k === 'cash') data[k] = integer(prefix + k, 0, k === 'minutes' ? 1000000 : 1e13);
      else if (a.groups?.[id]) {
        if (text(prefix + k)) throw new Error('سود گروه ثبت‌شده فقط از فاکتورها خوانده می‌شود.');
        data[k] = 0;
      } else {
        const raw = toLatinDigits(text(prefix + k)).replace(/[٬,]/g, '');
        if (!/^-?\d+$/.test(raw) || Math.abs(Number(raw)) > 1e13)
          throw new Error('سود هر چهار حالت مقایسه را به تومان وارد کن.');
        data[k] = Number(raw);
      }
    }
    if (a.groups?.[id]) return { ...row, data };
    const net =
      data.after -
      data.before -
      (data.control - data.prior) -
      data.cash -
      data.minutes * (a.minuteValue ?? 0);
    return { ...row, data, net };
  });
}
export function componentSummary(p: Past) {
  return p.review.components
    ?.map(
      (r) =>
        r.title +
        ' · ' +
        (r.complete ? 'اجرا کامل' : 'اجرا ناقص') +
        ' · ' +
        decisions[r.decision] +
        ' · ' +
        (r.net != null
          ? 'برآورد مقایسه‌ای سود اقتصادی ' +
            r.net.toLocaleString('fa-IR') +
            (r.checked
              ? ' تومان بر اساس فاکتورهای دو گروه ' +
                r.checked.toLocaleString('fa-IR') +
                ' نفره و هزینه اعلامی مدیر، بدون اثبات علیت'
              : ' تومان بر مبنای گزارش مدیر، بدون راستی‌آزمایی گروه‌ها')
          : 'سهم مالی مستقل نامشخص' + (r.issue ? ' · ' + r.issue : '')) +
        (r.randomized && r.minimum ? ' · تخصیص تصادفی · حداقل سود ارزشمند '+r.minimum.toLocaleString('fa-IR')+
          (r.interval?' تومان · بازه تقریبی ۹۵٪ از '+r.interval[0].toLocaleString('fa-IR')+' تا '+r.interval[1].toLocaleString('fa-IR')+
            ' تومان · '+(r.interval[0]>r.minimum?'بالاتر از حداقل':r.interval[1]<0?'نشانه زیان':'برای توسعه کافی نیست'):
            ' تومان · نمونه کوچک یا پراکندگی صفر، شواهد ناکافی'):'')+
        (r.proof ? ' · ' + r.proof : ''),
    )
    .join('\n');
}
