// «کیمیاگر» (was «دستیار پیشخوان»): short, colloquial Persian advice for an owner standing at the counter ("چی بفروشم؟", "به کی زنگ
// بزنم؟"). Pure (tested in tests/assistant.test.mjs): the tools' definitions, the system prompt, the rule-based intent
// router that answers without a language model (the default, and the fallback when the model is off, unreachable or
// declines), and the composer of those answers. Every number comes from a tool result; nothing here invents one.

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const n = (v) => intFmt.format(Math.round(Number(v ?? 0)));
const toman = (v) => {
  const x = Number(v ?? 0);
  if (Math.abs(x) >= 1e6) return `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(Math.round(x / 1e5) / 10)} میلیون`;
  if (Math.abs(x) >= 1e4) return `${n(x / 1e3)} هزار`;
  return n(x);
};

/** Tool names the model may call; each is read-only and runs under the caller's own tenant (RLS). */
export const TOOL_NAMES = ['today_tasks', 'who_to_call', 'what_to_sell', 'what_to_order', 'customer_segments'];

/** Function definitions for OpenAI-compatible function calling (DeepSeek): none takes an argument. */
export const TOOLS = [
  { name: 'today_tasks', description: 'کارهای امروز: پیشنهادهای هوشمند منتظر تأیید یا آماده اجرا، با سود خالص مورد انتظار هرکدام. برای «امروز چکار کنم؟».' },
  { name: 'who_to_call', description: 'مشتری‌های همیشگی که از موعد خریدشان گذشته و رضایت پیام دارند، به ترتیب ارزش؛ با چند روز گذشته، فاصله معمول و دسته محبوب. برای «به کی زنگ بزنم؟».' },
  { name: 'what_to_sell', description: 'چه چیزی را امروز پیشنهاد بدهم: کالای مکمل پرسود سر صندوق، بسته‌های پیشنهادی و کالای راکدی که باید آب شود. برای «چی بفروشم؟».' },
  { name: 'what_to_order', description: 'کالاهایی که به نقطه سفارش رسیده‌اند و چند عدد باید سفارش داد (از پیش‌بینی هفتگی با اثر نوروز و فصل). برای «چی سفارش بدم؟».' },
  { name: 'customer_segments', description: 'خلاصه گروه‌های مشتری: ویژه، در خطر، ازدست‌رفته، تازه؛ و محلی، گردشگر، عمده‌فروش. برای «مشتری‌هام چطورن؟».' },
].map((t) => ({ ...t, parameters: { type: 'object', properties: {}, additionalProperties: false } }));

export const SYSTEM_PROMPT = `تو «کیمیاگر»، مشاور هوشمند یک مغازه در بازار جنوب ایران هستی و با صاحب مغازه حرف می‌زنی که پشت پیشخوان ایستاده و وقت ندارد.
- فقط فارسی محاوره‌ای، کوتاه: حداکثر سه جمله یا سه مورد شماره‌دار. بدون مقدمه و تعارف.
- هر عدد و اسم فقط از نتیجه ابزارها بیاید؛ اگر ابزار چیزی نداد، همین را ساده بگو. حدس نزن و عدد نساز.
- تخفیف پیشنهاد نکن مگر ابزار آن را با سود خالص مثبت آورده باشد. فوریت یا کمبود ساختگی نگو.
- پیام یا تخفیف پرریسک فقط با تأیید خود صاحب مغازه فرستاده می‌شود؛ تو چیزی نمی‌فرستی و چیزی را تغییر نمی‌دهی.
- اگر سؤال به کار مغازه ربطی ندارد، کوتاه بگو در این مورد کمکی از دستت برنمی‌آید.`;

const norm = (s) => String(s ?? '').replace(/[يى]/g, 'ی').replace(/ك/g, 'ک').replace(/[‌‏‎]/g, ' ').replace(/\s+/g, ' ').trim();

/** A transcript from the browser's speech recognition or typed text, cleaned; null when empty or too long. */
export function cleanMessage(text, max = 500) {
  const s = norm(text);
  return s && s.length <= max ? s : null;
}

const RULES = [
  { tool: 'who_to_call', re: /زنگ|تماس|بزنگم|تلفن|کی رو بگیرم/ },
  { tool: 'what_to_order', re: /سفارش|بخرم|خرید کنم|موجودی|تموم|ته کشید|انبار/ },
  { tool: 'what_to_sell', re: /بفروشم|فروش|پیشنهاد بدم|چی بدم|بسته|باندل|مکمل|راکد|بفروشیم/ },
  { tool: 'customer_segments', re: /مشتری|گروه|گردشگر|توریست|عمده|محلی|وی ?آی ?پی/ },
  { tool: 'today_tasks', re: /امروز|کار|چیکار|چه کار|برنامه|تأیید|تایید/ },
];

/** Without a model: which tool answers this question (the first rule that matches; «today» by default). */
export function ruleIntent(text) {
  const s = norm(text);
  return RULES.find((r) => r.re.test(s))?.tool ?? 'today_tasks';
}

/** Without a model: the answer from one tool's result, in the same short colloquial style. */
export function ruleAnswer(tool, r) {
  switch (tool) {
    case 'who_to_call': {
      const l = r?.customers ?? [];
      if (!l.length) return 'امروز مشتری همیشگی‌ای نیست که مدتی نیامده باشد و بشود بهش پیام داد.';
      return `امروز به این‌ها پیام بده:\n${l.slice(0, 3).map((c, i) => `${n(i + 1)}. ${c.name}، ${n(c.days_since)} روزه نیومده (معمولاً هر ${n(c.usual_days)} روز)${c.favourite ? `، ${c.favourite} دوست داره` : ''}`).join('\n')}\nفقط احوال‌پرسی؛ تخفیف لازم نیست.`;
    }
    case 'what_to_sell': {
      const out = [];
      for (const a of (r?.addons ?? []).slice(0, 2)) out.push(`هر کی ${a.with} برد، ${a.product} رو هم پیشنهاد بده (${n(a.share_pct)}٪ می‌برن، هر کدوم ${toman(a.unit_profit)} سود)`);
      for (const d of (r?.dead_stock ?? []).slice(0, 1)) out.push(`${d.product} مدتیه فروش نرفته (${n(d.on_hand)} تا تو انبار)؛ جلوی چشم بذارش`);
      if (!out.length) return 'فعلاً داده کافی نیست که بگم چی با چی خریده می‌شه؛ با ثبت فروش‌ها دقیق‌تر می‌شه.';
      return out.map((x, i) => `${n(i + 1)}. ${x}`).join('\n');
    }
    case 'what_to_order': {
      const l = r?.products ?? [];
      if (!l.length) return 'فعلاً کالایی به نقطه سفارش نرسیده.';
      return `این‌ها رو سفارش بده:\n${l.slice(0, 3).map((p, i) => `${n(i + 1)}. ${p.product}: ${n(p.order_qty)} تا (موجودی ${n(p.on_hand)})${p.events?.length ? `، ${p.events.join(' و ')} در پیشه` : ''}`).join('\n')}`;
    }
    case 'customer_segments': {
      const s = r?.segments ?? {};
      const m = r?.market ?? {};
      const parts = [];
      if (s.at_risk) parts.push(`${n(s.at_risk)} مشتری دارن می‌رن`);
      if (s.vip) parts.push(`${n(s.vip)} مشتری ویژه داری`);
      if (m.tourist) parts.push(`${n(m.tourist)} گردشگر`);
      if (m.wholesaler) parts.push(`${n(m.wholesaler)} عمده‌خر`);
      return parts.length ? `${parts.join('، ')}.` : 'هنوز مشتری کافی ثبت نشده که گروه‌بندی کنم.';
    }
    default: {
      const l = r?.tasks ?? [];
      if (!l.length) return 'امروز کاری منتظرت نیست.';
      return `کارهای امروز:\n${l.slice(0, 3).map((t, i) => `${n(i + 1)}. ${t.title}${t.customer ? ` (${t.customer})` : ''}${Number(t.expected_net_profit) > 0 ? `، حدود ${toman(t.expected_net_profit)} سود` : ''}`).join('\n')}`;
    }
  }
}

/**
 * Where to act on an answer (0172+): links built from the same tool results on the server, never from the model's text.
 * who_to_call: a «call» link per customer the answer names (tel:, the seller's own phone) and the call list on the home page to record
 * what happened; today's tasks: their pages; what to sell / order / the groups: the page that does it. At most 7.
 */
export function actionsFor(tool, r) {
  const out = [];
  switch (tool) {
    case 'who_to_call':
      for (const c of (r?.customers ?? []).slice(0, 3)) {   // the three the answer names
        if (c.phone) out.push({ label: `📞 ${c.name}`, href: `tel:${c.phone}` });
      }
      if ((r?.customers ?? []).length) out.push({ label: 'پیام آماده و ثبت نتیجه تماس‌ها', href: '/#calls-h' });
      break;
    case 'what_to_sell':
      if ((r?.addons ?? []).length) out.push({ label: 'برگه پیشخوان برای چاپ', href: '/sell/counter' });
      if ((r?.dead_stock ?? []).length) out.push({ label: 'تخفیف پله‌ای کالای راکد', href: '/pricing' });
      break;
    case 'what_to_order':
      if ((r?.products ?? []).length) out.push({ label: 'فهرست خرید و نقطه سفارش', href: '/forecast' });
      break;
    case 'customer_segments':
      out.push({ label: 'گروه‌های مشتری', href: '/customers' });
      break;
    default:
      for (const t of (r?.tasks ?? []).slice(0, 3)) if (t.link) out.push({ label: t.title, href: t.link });
  }
  return out;
}

/** The actions of every tool an answer used, without repeats (by link), at most 7. */
export function mergeActions(lists) {
  const seen = new Set(), out = [];
  for (const a of lists.flat()) {
    if (seen.has(a.href)) continue;
    seen.add(a.href); out.push(a);
    if (out.length === 7) break;
  }
  return out;
}

/** Text to read aloud (Web Speech API speechSynthesis on the client): the answer without list numbers. */
export const speakable = (text) => String(text).replace(/^[۰-۹0-9]+\.\s*/gm, '').replace(/\n+/g, '. ');
