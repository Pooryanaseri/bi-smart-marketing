// «ثبت فروش از بله» (migration 0163): what a member's message asks, and the bot's answers. Pure
// (tests/bale-sale.test.mjs); the webhook (app/api/webhooks/bale) and modules/bale-sales do the rest.
// The sentence is read by the same parser as «بگو چه فروختی» (voice-sale.mjs): prices come from the product list.
import { normalize } from './voice-sale.mjs';
import { toman } from './explain.mjs';

const fa = (n) => Number(n).toLocaleString('fa-IR');
const CONFIRM = new Set(['ثبت', 'ثبت کن', 'ثبتش کن', 'بله', 'اره', 'آره', 'باشه', 'اوکی', 'ok', 'okay', 'تایید', 'تأیید', 'درسته', '✅']);
const CANCEL = new Set(['نه', 'نخیر', 'حذف', 'پاک کن', 'بیخیال', 'ولش کن', 'no', '❌']);
const HELP = new Set(['راهنما', 'کمک', '/help', 'help', '/start', 'start', 'شروع']);
const TODAY = new Set(['امروز', 'فروش امروز', 'امروز چقدر', '/today']);
export const PAY_FA = { cash: 'نقد', pos: 'کارت‌خوان', bank: 'کارت به کارت', credit: 'نسیه' };

/** confirm | cancel | help | today | sale */
export function baleSaleIntent(text) {
  const raw = String(text ?? '').trim();
  const t = normalize(raw).replace(/[✅❌]/g, '').trim();
  if (CONFIRM.has(raw) || CONFIRM.has(t)) return 'confirm';
  if (CANCEL.has(raw) || CANCEL.has(t)) return 'cancel';
  if (HELP.has(t) || /^\/start(@\w+)?$/.test(raw)) return 'help';
  if (TODAY.has(t)) return 'today';
  return 'sale';
}

/** The reply keyboard under a draft: «ثبت» and «نه», gone after one tap. */
export const DRAFT_KEYBOARD = { keyboard: [[{ text: 'ثبت' }, { text: 'نه' }]], resize_keyboard: true, one_time_keyboard: true };
export const NO_KEYBOARD = { remove_keyboard: true };

export function helpText(store) {
  return [
    `ثبت فروش ${store} از همین‌جا:`,
    'یک جمله بنویسید، مثلاً «۲ شال نخی و یه جوراب، کارت‌خوان ۰۹۱۲۳۴۵۶۷۸۹».',
    'تعداد با عدد یا حروف، نام کالا مثل فهرست کالاها؛ قیمت از فهرست کالاها برداشته می‌شود.',
    'روش پرداخت (نقد، کارت‌خوان، کارت به کارت، نسیه) و شماره مشتری اختیاری است؛ بی‌روش پرداخت، نقد.',
    'پیش‌نویس را می‌فرستم؛ با «ثبت» فاکتور ساخته می‌شود، با «نه» پاک می‌شود. «امروز» فروش امروز را می‌گوید.',
    'برای قطع اتصال «لغو» بفرستید.',
  ].join('\n');
}

/** The draft, line by line, with what it adds up to; what no product matched is said, not guessed. */
export function draftText(parsed) {
  const lines = parsed.items.map((i) => `• ${fa(i.qty)} × ${i.name}: ${toman(i.qty * i.price)}`);
  const total = parsed.items.reduce((s, i) => s + i.qty * i.price, 0);
  return [
    'پیش‌نویس فروش:',
    ...lines,
    `جمع: ${toman(total)} · ${PAY_FA[parsed.pay ?? 'cash']}${parsed.pay ? '' : ' (پیش‌فرض)'}`,
    ...(parsed.phone ? [`مشتری: ${parsed.phone.replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)])}`] : []),
    ...(parsed.unmatched.length ? [`پیدا نشد (ثبت نمی‌شود): ${parsed.unmatched.join('، ')}`] : []),
    'درست است؟ «ثبت» یا «نه».',
  ].join('\n');
}

export function noMatchText(parsed) {
  return parsed.unmatched.length
    ? `کالایی با این نام پیدا نکردم: ${parsed.unmatched.join('، ')}. نام کالا را همان‌طور که در فهرست کالاهاست بنویسید.`
    : 'کالایی در پیام پیدا نکردم. مثلاً بنویسید «۲ شال نخی نقد». «راهنما» برای نمونه‌های بیشتر.';
}

export function savedText(r) {
  return [`✅ ثبت شد: فاکتور ${r.order_number} · ${toman(r.total)}`,
    ...(Number(r.due) > 0 ? [`مانده (نسیه): ${toman(r.due)}`] : []),
    ...(r.new_customer ? ['مشتری تازه ثبت شد (پیامک تبلیغی فقط با رضایت او، از صفحه مشتری).'] : []),
  ].join('\n');
}

export function todayText(d) {
  return Number(d.orders) > 0
    ? `امروز تا الان: ${fa(d.orders)} فاکتور، ${toman(d.revenue)} فروش، ${toman(d.net_profit)} سود خالص.`
    : 'امروز هنوز فروشی ثبت نشده است.';
}

export function reminderText(store) {
  return `امروز هنوز فروشی برای ${store} ثبت نشده. اگر فروش داشتید، همین‌جا بنویسید؛ مثلاً «۲ شال نخی نقد». اگر نخواستید، «لغو» بفرستید.`;
}
