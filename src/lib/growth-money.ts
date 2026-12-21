// Consume the entire amount, never just the last numeric fragment.
const words: Record<string, number> = {
  صفر: 0,
  یک: 1,
  یه: 1,
  دو: 2,
  سه: 3,
  چهار: 4,
  پنج: 5,
  شش: 6,
  هفت: 7,
  هشت: 8,
  نه: 9,
  ده: 10,
  یازده: 11,
  دوازده: 12,
  سیزده: 13,
  چهارده: 14,
  پانزده: 15,
  شانزده: 16,
  هفده: 17,
  هجده: 18,
  نوزده: 19,
  بیست: 20,
  سی: 30,
  چهل: 40,
  پنجاه: 50,
  شصت: 60,
  هفتاد: 70,
  هشتاد: 80,
  نود: 90,
  صد: 100,
  یکصد: 100,
  دویست: 200,
  سیصد: 300,
  چهارصد: 400,
  پانصد: 500,
  پونصد: 500,
  ششصد: 600,
  هفتصد: 700,
  هشتصد: 800,
  نهصد: 900,
};
const scales: Record<string, number> = { هزار: 1e3, میلیون: 1e6, میلیارد: 1e9 };
const question = 'سقف هزینه مستقیم امروز را با یک عدد و واحد تومان یا ریال می‌گویی؟';
function amount(tokens: string[]) {
  let group = 0,
    total = 0,
    scale = Infinity,
    previous = Infinity,
    expect = true;
  for (const t of tokens) {
    if (t === 'و') {
      if (expect) return;
      expect = true;
      continue;
    }
    if (Object.hasOwn(scales, t)) {
      const m = scales[t];
      if (expect || !group || m >= scale || group * m >= scale) return;
      total += group * m;
      group = 0;
      scale = m;
      previous = Infinity;
      continue;
    }
    const n = /^\d+$/.test(t) ? Number(t) : words[t];
    if (!expect || !Number.isSafeInteger(n) || n >= previous || n >= scale) return;
    group += n;
    previous = n >= 100 && n % 100 === 0 ? 100 : n >= 20 && n < 100 && n % 10 === 0 ? 10 : 0;
    expect = false;
  }
  if (!expect && group < scale) return total + group;
}
export function budgetOf(text: string): { budget?: number; question?: string } {
  const zero = /بودجه ندار|پول ندار|بدون هزینه|بدون بودجه|بودجه (?:امروز )?صفر|هیچ بودجه ای ندار/.test(text);
  const units = [...text.matchAll(/تومان|تومن|ریال/g)];
  if (!/بودجه|سقف هزینه|پول دار|برای هزینه|برای خرج|هزینه می کنم/.test(text) && !zero) return {};
  if (
    /هفتگی|هفته|ماه|سالانه|سال جاری|فردا|دیروز|[شچ]نبه|به ازای|به ازاء|هر\s*(?:تماس|مشتری|فاکتور|نفر|ارسال|پیام|پیشنهاد|اقدام|بار)|(?:هزینه|خرج|مصرف)\s*(?:شد|کرد|شده)|باقی مانده|مونده|قبلا|بوده|داشتم|ولی|اما|(?:تومان|تومن|ریال).*(?:\d|هزار|میلیون)/.test(
      text.replace(/\d+ *(?:دقیقه|ساعت)/g, ''),
    )
  )
    return {
      question:
        'سقف هزینه کل امروز را به تومان بگو. بودجه هفتگی یا ماهانه، هزینه هر مورد و مبلغ خرج‌شده را جدا نگه دار.',
    };
  if (!units.length) return zero ? { budget: 0 } : /\d|هزار|میلیون|میلیارد/.test(text) ? { question } : {};
  const clause = text.split(/[،؛.]/).find((s) => /تومان|تومن|ریال/.test(s)) ?? text;
  if (
    /(?:تومن|تومان|ریال)\s*(?:رو|را)?\s*[،.]?\s*(?:ندار|نیست|نمی)|بودجه(?: ام)? .*?(?:ندارم|نیست)\s*(?:،|$)/.test(
      text.replace(/امکان تماس ندارم/g, ''),
    )
  )
    return { question };
  if (
    units.length !== 1 ||
    /ندار|نیست|نمی|نمیت|منفی|کمتر از|بیشتر از|(?:^|\s)(یا|تا|بین|حدود|تقریبا|نیم|ربع)(?:\s|$)|[-٫./]\s*\d/.test(
      clause.replace(/امکان تماس ندارم/g, ''),
    )
  )
    return { question };
  const before = text
    .slice(0, units[0].index)
    .replace(/(\d)(?=[آ-ی])/g, '$1 ')
    .trim()
    .split(/\s+/);
  const tokens: string[] = [];
  while (before.length) {
    const t = before.at(-1)!;
    if (!/^\d+$/.test(t) && !Object.hasOwn(words, t) && !Object.hasOwn(scales, t) && t !== 'و') break;
    tokens.unshift(before.pop()!);
  }
  if (tokens[0] === 'و') tokens.shift();
  if (
    /\d|میلیون|هزار|میلیارد/.test(before.join(' ').replace(/\d+ *(?:دقیقه|ساعت)/g, '')) ||
    /\d+ *(میلیون|هزار) و \d+/.test(text)
  )
    return { question };
  const n = amount(tokens);
  if (
    n == null ||
    !Number.isSafeInteger(n) ||
    n > 1e13 * (units[0][0] === 'ریال' ? 10 : 1) ||
    (zero && n !== 0)
  )
    return { question };
  return { budget: Math.floor(n / (units[0][0] === 'ریال' ? 10 : 1)) };
}
