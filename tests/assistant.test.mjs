// «کیمیاگر»: the rule router and composer (the default mode, and the fallback when the model is off) — pure.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { portfolioLimits, requestedGoalMonths, actionsFor, comparisonWindows, questionParts, productTerm, reportEnd, contextualQuestion, periodDays, guideTopic, cleanMessage, mergeActions, ruleAnswer, ruleIntent, speakable, SYSTEM_PROMPT, TOOL_NAMES, TOOLS } from '../src/lib/assistant.mjs';

test('the counter questions go to the right tool', () => {
  assert.equal(ruleIntent('چی بفروشم؟'), 'what_to_sell');
  assert.equal(ruleIntent('به کی زنگ بزنم؟'), 'who_to_call');
  assert.equal(ruleIntent('چي سفارش بدم'), 'what_to_order', 'Arabic ی is read too');
  assert.equal(ruleIntent('مشتری‌های گردشگرم چند تان'), 'customer_segments');
  assert.equal(ruleIntent('امروز چیکار کنم'), 'today_tasks');
  assert.equal(ruleIntent('سلام'), 'today_tasks', 'anything else: today\'s tasks');
});

test('answers are short, from the tool result only, and say so when there is nothing', () => {
  const calls = ruleAnswer('who_to_call', { customers: [
    { name: 'مریم', days_since: 45, usual_days: 20, favourite: 'شال' },
    { name: 'رضا', days_since: 60, usual_days: 30, favourite: null },
    { name: 'سارا', days_since: 31, usual_days: 15 }, { name: 'نفر چهارم', days_since: 99, usual_days: 9 }] });
  assert.match(calls, /پیام بده/);
  assert.match(calls, /مریم، ۴۵ روزه نیومده \(معمولاً هر ۲۰ روز\)، شال دوست داره/);
  assert.doesNotMatch(calls, /نفر چهارم/, 'three at most');
  assert.match(calls, /تخفیف لازم نیست/);
  assert.match(ruleAnswer('who_to_call', { customers: [] }), /نیست/);
  const sell = ruleAnswer('what_to_sell', { addons: [{ with: 'مانتو', product: 'شال', share_pct: 34, unit_profit: 120000 }], dead_stock: [{ product: 'کیف', on_hand: 7 }] });
  assert.match(sell, /هر کی مانتو برد، شال رو هم پیشنهاد بده \(۳۴٪ می‌برن، هر کدوم ۱۲۰ هزار سود\)/);
  assert.match(sell, /کیف مدتیه فروش نرفته \(۷ تا/);
  assert.match(ruleAnswer('what_to_sell', {}), /داده کافی نیست/);
  assert.match(ruleAnswer('what_to_order', { products: [{ product: 'خرما', order_qty: 12, on_hand: 3, events: ['نوروز و خرید شب عید'] }] }), /خرما: ۱۲ تا \(موجودی ۳\)، نوروز و خرید شب عید در پیشه/);
  assert.equal(ruleAnswer('customer_segments', { segments: { at_risk: 5, vip: 2 }, market: { tourist: 9 } }), '۵ مشتری دارن می‌رن، ۲ مشتری ویژه داری، ۹ گردشگر.');
  assert.match(ruleAnswer('today_tasks', { tasks: [{ title: 'پیام بازگشت', expected_net_profit: 2500000 }] }), /پیام بازگشت، حدود ۲٫۵ میلیون سود/);
  assert.equal(ruleAnswer('today_tasks', { tasks: [] }), 'امروز کاری منتظرت نیست.');
});

test('tools are read-only and argument-free; the prompt forbids invented numbers and fake urgency', () => {
  assert.deepEqual(TOOLS.map((t) => t.name), TOOL_NAMES);
  for (const t of TOOLS) assert.deepEqual(t.parameters, { type: 'object', properties: {}, additionalProperties: false });
  assert.match(SYSTEM_PROMPT, /عدد نساز/);
  assert.match(SYSTEM_PROMPT, /فوریت یا کمبود ساختگی نگو/);
  assert.match(SYSTEM_PROMPT, /تأیید خود صاحب مغازه/);
});

test('input cleaning and the spoken form', () => {
  assert.equal(cleanMessage('  چي   بفروشم؟ '), 'چی بفروشم؟');
  assert.equal(cleanMessage(''), null);
  assert.equal(cleanMessage('x'.repeat(501)), null);
  assert.equal(speakable('کارهای امروز:\n۱. اول\n۲. دوم'), 'کارهای امروز:. اول. دوم');
});

test('actions: where to act on an answer, from the tool results (never the model\'s text)', () => {
  const calls = actionsFor('who_to_call', { customers: [
    { name: 'مریم احمدی', phone: '09121111111' }, { name: 'علی رضایی', phone: '09122222222' }, { name: 'بی‌شماره', phone: null }] });
  assert.deepEqual(calls.map((a) => a.href), ['tel:09121111111', 'tel:09122222222', '/#calls-h']);
  assert.match(calls[0].label, /مریم احمدی/);
  assert.deepEqual(actionsFor('who_to_call', { customers: [] }), [], 'nobody to call: no links');
  assert.deepEqual(actionsFor('what_to_sell', { addons: [{}], dead_stock: [{}] }).map((a) => a.href), ['/sell/counter', '/pricing']);
  assert.deepEqual(actionsFor('what_to_order', { products: [{}] }).map((a) => a.href), ['/forecast']);
  assert.deepEqual(actionsFor('today_tasks', { tasks: [{ title: 'کمپین', link: '/report#campaigns-h' }, { title: 'بی‌پیوند' }] }),
    [{ label: 'کمپین', href: '/report#campaigns-h' }]);
  const merged = mergeActions([calls, actionsFor('customer_segments', {}), calls]);
  assert.equal(merged.length, 4, 'no repeats');
  assert.equal(mergeActions([Array.from({ length: 10 }, (_, i) => ({ label: String(i), href: `/x${i}` }))]).length, 7);
});

test('merchant questions use matching evidence and preserve the reference of a follow-up', () => {
  for (const [question, expected] of [
    ['چرا این هفته فروشم کم شد؟', 'sales_report'], ['چند مشتری جدید دارم؟', 'sales_report'],
    ['کدام مشتری‌ها هنوز خرید دوم نکردند؟', 'single_purchase'], ['نرخ خرید دوم چند است؟', 'performance'],
    ['چطوری اکسل رو وارد کنم؟', 'app_guide'], ['پایتخت کجاست؟', 'clarify'],
    ['هوا چطوره؟', 'clarify'],
  ]) assert.equal(ruleIntent(question), expected);
  assert.equal(guideTopic('چطور اکسل وارد کنم؟').href, '/import');
  const q = contextualQuestion('حالا کدومشون مهم‌تره؟', [{role:'user',text:'به کی زنگ بزنم؟'}]);
  assert.equal(ruleIntent(q), 'who_to_call');
  assert.match(ruleAnswer('who_to_call', {customers:[{name:'مریم',days_since:45,usual_days:20}]}, q), /اولویت اول.*مریم/);
});

test('rolling reports compare invoices, preserve zero, and identify missing data', () => {
  assert.equal(periodDays('۱۴ روز اخیر'), 14);
  assert.equal(periodDays('۲ هفته اخیر'), 14);
  assert.equal(periodDays('۳۷۰ روز اخیر'), null);
  const report = {days:7,as_of:'2026-11-25',previous:{new_customers:0},current:{new_customers:12}};
  assert.match(ruleAnswer('sales_report', report, 'چند مشتری جدید دارم؟'), /از ۰ به ۱۲/);
  assert.match(ruleAnswer('what_to_order', {products:[],calculated:false}), /در دسترس نیست/);
  assert.match(ruleAnswer('what_to_order', {products:[],calculated:true}), /به نقطه سفارش نرسیده/);
  assert.match(ruleAnswer('customer_segments', {segments:{new:12},market:{local:12}}), /۱۲ مشتری تازه/);
});

test('general guidance is labelled separately from store measurements', () => {
  const q = 'چطور فروش رو بیشتر کنم؟';
  assert.equal(ruleIntent(q), 'general_advice');
  assert.match(ruleAnswer('general_advice', {}, q), /^پیشنهاد عمومی/);
  assert.equal(periodDays('فروش امروز چقدر بود؟'), 1);
  assert.equal(ruleIntent('فروش امروز'), 'sales_report');
});

test('lookup distinguishes a product from restocking and remembers its name', () => {
  const first = 'موجودی شال نخی چقدره؟';
  assert.equal(ruleIntent(first), 'product_lookup');
  assert.equal(productTerm(first), 'شال نخی');
  const follow = contextualQuestion('قیمتش چنده؟', [{role:'user',text:first}]);
  assert.equal(productTerm(follow), 'شال نخی');
  assert.match(ruleAnswer('product_lookup', {term:'شال',products:[]}), /پیدا نکردم/);
  assert.match(ruleAnswer('product_lookup', {term:'شال',products:[{name:'شال',sku:'A',sale_price:12,on_hand:0}]}), /موجودی: ۰/);
  assert.equal(ruleIntent('گردش موجودی چقدر است؟'), 'performance');
});

test('explicit rolling comparisons and follow-up periods retain their meaning', () => {
  assert.deepEqual(comparisonWindows('فروش ٧ روز اخیر را با ۳۰ روز اخیر مقایسه کن'), [7,30]);
  assert.deepEqual(comparisonWindows('فروش ۷ روز را با ۴۰۰ روز مقایسه کن'), [7,null]);
  assert.equal(reportEnd('فروش امروز', '2025-12-31'), '2026-01-01');
  const follow = contextualQuestion('ماه چی؟', [{role:'user',text:'پرفروش‌ترین کالاهای ۷ روز اخیر کدامند؟'}]);
  assert.equal(periodDays(follow),30);
  assert.equal(ruleIntent(follow),'product_ranking');
  assert.match(ruleAnswer('product_ranking',{days:7,end:'2026-01-01',by:'profit',products:[]}), /پیدا نشد/);
});

test('separate actionable questions without splitting product names or comparison windows', () => {
  assert.deepEqual(questionParts('چی سفارش بدم؟ و به کی زنگ بزنم؟'), ['چی سفارش بدم','به کی زنگ بزنم']);
  const q = 'قیمت «نمک و فلفل» چنده؟';
  assert.deepEqual(questionParts(q),[q]);
});

test('Iranian calendar boundaries and scoped sales questions', async () => {
  const {salesPeriod} = await import('../src/lib/sales-period.mjs');
  const {salesItem} = await import('../src/lib/assistant.mjs');
  const period = q => salesPeriod(q,'2026-11-25',30,'2026-11-25');
  assert.equal(period('از شنبه تا امروز').start,'2026-11-21');
  assert.equal(period('هفته قبل').end,'2026-11-21');
  assert.equal(period('این ماه').end,'2026-11-26');
  assert.equal(period('این ماه').start,period('از اول آذر').start);
  assert.equal(period('ماه قبل').end,period('این ماه').start);
  assert.equal(salesItem('شال نخی این هفته چقدر فروخته؟'),'شال نخی');
  assert.equal(ruleIntent('فروش «A-123» این ماه چقدر بود؟'),'product_sales');
});

test('store questions keep the metric and use only the requested calendar period', () => {
  assert.equal(ruleIntent('سودم چقدر شد؟'), 'sales_report');
  const follow = contextualQuestion('ماه قبلش چطور؟', [{role:'user',text:'فروش این ماه چقدر بود؟'}]);
  assert.equal(ruleIntent(follow), 'sales_report');
  assert.match(follow, /ماه قبل/);
  assert.doesNotMatch(follow, /این ماه/);
  assert.deepEqual(questionParts('موجودی کیف و فروش این هفته چقدره؟'), ['موجودی کیف', 'فروش این هفته چقدره']);
  assert.equal(ruleIntent('هوای امروز چطوره؟'), 'clarify');
  assert.equal(ruleIntent('بهترین مشتری من کیه؟'), 'customer_criterion');
  assert.equal(cleanMessage({message:'فروش'}), null);
});

test('reorder answer separates missing, expired, assessed zero and positive forecasts', () => {
  const ask = result => ruleAnswer('what_to_order', result);
  assert.match(ask({calculated:false,products:[]}), /در دسترس نیست/);
  const run = {calculated:true,forecast_date:'2026-11-25',total:4,assessed:2};
  assert.match(ask({...run,assessed:0}), /برآورد سفارش با موجودی مشخص ندارم/);
  assert.match(ask({...run,products:[]}), /۲ از ۴.*\n.*به نقطه سفارش نرسیده/);
  assert.match(ask({...run,products:[{product:'کیف',order_qty:3,on_hand:0}]}), /کیف: ۳/);
});

test('general advice sends a fixed topic and falls back on invalid or unavailable service', async () => {
  const {guidanceTopic,requestGuidance} = await import('../src/lib/assistant-guidance.mjs');
  const topic = guidanceTopic('برای ویترین فروشگاه مشتری آزمایشی ۰۹۱۲۰۰۰۰۰۰۰ ایده بده');
  const ask = send => requestGuidance(topic, {}, Date.now()+3000, send);
  const success = await ask(async (_url, request) => {
    const body=JSON.parse(request.body);
    assert.deepEqual(body.messages.slice(1), [{role:'user',content:'ویترین'}]);
    return Response.json({choices:[{finish_reason:'stop',message:{content:'کالاهای مکمل را کنار هم نمایش بده.'}}]});
  });
  assert.match(success.reply,/پیشنهاد عمومی/);
  for (const send of [async()=>new Response('{'),async()=>new Response('',{status:429}),async()=>{throw new Error('timeout')},
    async()=>Response.json({choices:[{finish_reason:'stop',message:{content:'فروش شما ۲۱۰ تومان است'}}]})]) {
    assert.ok((await ask(send)).reason);
  }
  let sent=false;
  await requestGuidance('مشتری آزمایشی',{},Date.now()+3000,()=>{sent=true});
  assert.equal(sent,false);
});

test('thirty merchant help queries reach the documented application pages', async () => {
  const {access} = await import('node:fs/promises');
  for (const [path, queries] of [
    ['/import',['راهنمای اکسل','ورود داده کجاست؟','فایل اکسل را چطور وارد کنم؟','فایل xls باز نمیشه','از کجا فایل فروش وارد کنم؟']],
    ['/sell',['راهنمای ثبت فروش','ثبت فروش کجاست؟','از کجا ثبت فاکتور کنم؟','راهنمای ثبت فاکتور']],
    ['/accounting',['حسابداری کجاست؟','راهنمای حسابداری','فاکتور اشتباه را چطور باطل کنم؟','ابطال فاکتور از کجا در حسابداری است؟']],
    ['/competitors',['رقبا کجاست؟','راهنمای رقبا','از کجا رقیب را ببینم؟']],
    ['/uplift',['راهنمای کمپین','اثر پیام کجاست؟','نتیجه کمپین را کجا ببینم؟']],
    ['/pricing',['راهنمای تخفیف','قیمت گذاری کجاست؟','از کجا تخفیف را تنظیم کنم؟']],
    ['/goal',['راهنمای هدف درآمد','هدف سود کجاست؟','هدف فروش را کجا ثبت کنم؟','از کجا هدف دوره را ببینم؟']],
    ['/settings',['تنظیمات کجاست؟','راهنمای پیامک','از کجا تنظیمات را پیدا کنم؟','پیامک را کجا تنظیم کنم؟']],
  ]) {
    await access(new URL('../app'+path+'/page.tsx',import.meta.url));
    for (const query of queries) {
      assert.equal(ruleIntent(query),'app_guide',query);
      assert.equal(guideTopic(query).href,path,query);
    }
  }
});

test('goal periods retain full numbers and understand store terminology', () => {
  for (const [text, months] of [['هدف درآمد', null], ['هدف فروش ١٢ ماهه', 12], ['هدف شش‌ماهه', 6],
    ['هدف سه ماهه', 3], ['هدف یک‌ساله', 12], ['هدف ۱۶ ماهه', 16], ['هدف دو ساله', 24], ['هدف ماهانه', 1]]) {
    assert.equal(requestedGoalMonths(text), months, text);
  }
});

test('portfolio constraints retain units, zero and per-offer time; ambiguous amounts need clarification', () => {
  for (const [q,limits] of [
    ['هدف ۶ ماهه',{}],
    ['وقت بررسی هر پیشنهاد ۲ دقیقه و وقت امروز ١ ساعت، بودجه ۳۰۰٬۰۰۰ ریال و حداقل حاشیه سود ۱۵ درصد',{review:2,minutes:60,cash:30000,margin:15}],
    ['صفر هزینه؟ بدون هزینه و ۰ دقیقه',{cash:0,minutes:0}],
    ['۱٫۵ میلیون تومان بودجه',{cash:1500000}],
  ]) assert.deepEqual(portfolioLimits(q),limits,q);
  for (const q of ['۱۰ تا ۲۰ دقیقه','یک ساعت','۲۰ دقیقه یا ۴۰ دقیقه','بودجه ۱۲,۵۰۰۰ تومان',
    'بودجه -۲۰۰ تومان','۲ دقیقه برای هر پیشنهاد و زمان هر پیشنهاد ۳ دقیقه','حداقل بودجه ۲۰ تومان',
    'هدف ۵۰۰ میلیون تومان و بودجه ۴۰۰ تومان','حاشیه سود ۱۲۰ درصد','بودجه ۳۰']) assert.equal(portfolioLimits(q),null,q);
});

test('editing one resource keeps the horizon and other constraints until the topic changes', async () => {
  const {portfolioRequest} = await import('../src/lib/assistant.mjs');
  const first = 'کدام اقدام برای هدف شش ماهه با ۲۰ دقیقه وقت، بودجه ۳۰۰ هزار تومان و حاشیه سود ۱۵ درصد مناسب است؟';
  const user = text => ({role:'user',text});
  const history = [user(first),{role:'assistant',text:'بودجه ۹ میلیون تومان'},user('حالا بودجه ۱ میلیون تومان چی؟')];
  assert.deepEqual(portfolioRequest('فقط ۰ دقیقه وقت دارم',history),{months:6,limits:{cash:1e6,minutes:0,margin:15}});
  assert.equal(portfolioRequest('برای سه ماهه چی؟',history).months,3);
  assert.equal(portfolioRequest('برای سه ماهه چی؟',history).limits.cash,1e6);
  assert.equal(portfolioRequest('۱۰ تا ۲۰ دقیقه چی؟',history).limits,null);
  assert.equal(portfolioRequest('بودجه ۵۰۰ هزار تومان', [...history,user('فروش دیروز چقدر بود؟')]),undefined);
  assert.equal(portfolioRequest('قیمت ساعت چنده؟',history),undefined);
  assert.deepEqual(portfolioRequest('۱۲ دقیقه', [...history,user('۱۰ تا ۲۰ دقیقه چی؟')]).limits,
    {cash:1e6,minutes:12,margin:15});
});

test('restock requests identify the purchase budget separately from other decision limits', async()=>{
  const {restockRequest}=await import('../src/lib/assistant.mjs');
  assert.deepEqual(restockRequest('برای هدف شش ماهه با ۲٫۵ میلیون تومان چه کالایی بخرم؟'),{cash:2500000});
  assert.deepEqual(restockRequest('با بودجه خرید کالا ۰ تومان چی بخرم؟'),{cash:0});
  assert.deepEqual(restockRequest('با این بودجه چه کالاهایی بخرم؟'),{cash:null});
  assert.deepEqual(restockRequest('با ۱۰ تا ۲۰ میلیون تومان چی بخرم؟'),{cash:null});
  assert.equal(restockRequest('چی سفارش بدم؟'),undefined);
  assert.equal(restockRequest('کدام اقدام با بودجه ۳۰۰ تومان مناسب است؟'),undefined);
});
