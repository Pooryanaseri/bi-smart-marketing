import { test } from 'node:test';
import assert from 'node:assert/strict';
import { keys, detect, catalog, infer, groups } from '../src/modules/support/topics.ts';
import { readFinding, classify, priority, parseReport } from '../src/modules/support/finding.ts';
const samples = {
  reach: 'مغازه خلوته',
  convert: 'میان قیمت میپرسن ولی نمیخرن',
  basket: 'مبلغ هر فاکتور خیلی کم شده',
  sales: 'فروشمون خوابیده',
  ads: 'تبلیغات جواب نداده',
  price: 'مشتری میگه گرونه',
  brand: 'اعتماد ندارند',
  rivals: 'رقیب جدید آمد',
  location: 'جای پارک نیست',
  return: 'دیگه برنمی‌گردن',
  follow: 'پاسخ‌گویی کند است',
  service: 'شکایت زیاد شده',
  social: 'بازدید پست افت کرده',
  web: 'درگاه پرداخت خطا میده',
  booking: 'لغو نوبت زیاد داریم',
  cash: 'نقدينگي نداريم',
  margin: 'حاشیه سود کم شده',
  costs: 'اجاره بالاست',
  debt: 'چک‌های برگشتی زیاد شده',
  credit: 'شرایط اقساط پیچیده است',
  funding: 'قسط بانک زیاد است',
  books: 'مغایرت صندوق داریم',
  stock: 'جنس نداریم',
  stale: 'کالای راکد داریم',
  warehouse: 'اشتباه در انبارگردانی',
  supplier: 'تأمین‌کننده دیر میرسه',
  variety: 'تنوع مدل پایینه',
  shipping: 'تأخیر در تحویل زیاد است',
  full: 'صف طولانی داریم',
  quality: 'مرجوعی زیاد است',
  process: 'دوباره ثبت کردن باعث اتلاف وقت می‌شود',
  equipment: 'خرابی دستگاه زیاد شده',
  branches: 'اختلاف عملکرد شعبه‌ها',
  team: 'کارکنان آموزش ندیده‌اند',
  hiring: 'نیروی ماهر پیدا نمیشه',
  incentive: 'پورسانت مناسب نیست',
  shift: 'تداخل شیفت داریم',
  leadership: 'مقاومت در برابر تغییر',
  partners: 'بین شرکا اختلاف داریم',
  direction: 'استراتژی نداریم',
  risk: 'نوسان قیمت طلا',
  compliance: 'مشکل مالیاتی',
  safety: 'سرقت از مغازه',
  software: 'نرم افزار هنگ کرده',
  data: 'گزارش‌گیری اشتباه است',
  privacy: 'سطح دسترسی کارمندان زیاد است',
};
test('all categories have a Persian label, prompt and isolated example', () => {
  assert.deepEqual(Object.keys(samples).sort(), [...keys].sort());
  assert.equal(groups.length, 8);
  for (const [k, s] of Object.entries(samples)) {
    assert.ok(catalog[k].probe && catalog[k].label);
    assert.equal(infer(s), k, s + JSON.stringify(detect(s)));
  }
});
test('unrelated, denied or resolved issues are not selected', () => {
  for (const s of [
    'مشکل نقدینگی نداریم',
    'اختلاف شرکا حل شد',
    'شریکم و شرکا اختلاف ندارند',
    'موجودی کافی داریم',
    'کمبود موجودی نداریم',
    'مشکل ما قیمت نیست',
    'چک برگشتی نداریم',
    'عصرها بهتر است',
    'مغازه را دیروز باز کردم',
    'هیچ مشکل خاصی نداریم',
  ])
    assert.deepEqual(detect(s), [], s);
  assert.equal(infer('مشکل نقدینگی نداریم و اجاره بالاست'), 'costs');
  assert.equal(infer('کمبود کالا برطرف شد اما مشتری نمی‌خرد'), 'convert');
});
test('mixed imported reports need a choice, manual and custom topics survive editing', () => {
  const text = 'نقدينگي کم داریم، پورسانت هم عادلانه نیست';
  const imported = parseReport('شرح مسئله: ' + text);
  assert.equal(infer(imported.detail), 'other');
  assert.deepEqual(
    detect(imported.detail).map((x) => x.key),
    ['cash', 'incentive'],
  );
  const f = new FormData();
  for (const [k, v] of Object.entries({
    title: 'گزارش',
    detail: text,
    stage: 'open',
    confidence: 2,
    severity: 2,
    urgency: 2,
    impact: 'profit',
    topic: 'other',
  }))
    f.set(k, v);
  assert.match(priority([{ body: readFinding(f), origin: 'support' }], '2026-12-29').next, /چند موضوع/);
  f.set('topic', 'team');
  f.append('related', 'cash');
  f.append('related', 'cash');
  const b = readFinding(f);
  assert.equal(classify(b), 'team');
  assert.deepEqual(b.related, ['cash']);
  f.set('mode', 'manual');
  f.set('topic', 'other');
  f.set('detail', 'کمبود نقدینگی');
  assert.equal(classify(readFinding(f)), 'other');
  f.append('related', 'bogus');
  assert.throws(() => readFinding(f));
  assert.equal(classify({ title: 'بررسی', example: 'مغایرت حساب' }), 'books');
});

test('neutral descriptions and dissatisfied customers are distinguished', () => {
  assert.equal(infer('یک فروشگاه اینترنتی داریم'), 'other');
  assert.equal(infer('مشتری ناراضی است'), 'service');
  assert.equal(detect('نمیخرن')[0].phrase, 'نمیخرن');
  assert.equal(infer('مشکل تامین نداریم ولی آموزش فروشنده ضعیف است'), 'team');
});
test('colloquial observations retain separate causes and symptoms', () => {
  for (const [text, expected] of [
    ['همکارم برای هر تصمیمی منتظر منه', 'leadership'],
    ['پولامون توی جنس گیر کرده', 'stale'],
    ['خرج مغازه از درآمد بیشتر شده', 'costs'],
    ['مشکلی با جذب مشتری نداریم', 'other'],
    ['تبلیغات خوبه ولی فروشنده‌هامون جواب تلفن نمی‌دن', 'follow'],
    ['صندوق با موجودی حساب نمیخونه', 'books'],
    ['نقدینگی نداریم', 'cash'],
    ['فروش خوبه ولی سود نمی‌کنیم', 'margin'],
  ])
    assert.equal(infer(text), expected, text);
  assert.deepEqual(
    detect('فروشنده‌ها بلد نیستند شرایط اقساط رو توضیح بدن')
      .map((m) => m.key)
      .sort(),
    ['credit', 'team'],
  );
});

test('existing seller vocabulary also works on technical reports', () => {
  assert.equal(infer('ریزش مشتری زیاد شده'), 'return');
  assert.equal(infer('ریزش مشتری نداریم'), 'other');
  assert.equal(infer('شامپو ضد ریزش مو'), 'other');
});
