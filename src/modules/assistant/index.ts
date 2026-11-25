import 'server-only';
import { getActiveGoal, getGoalPlan } from '@/modules/goals';
import { toman } from '@/lib/explain.mjs';
import { pct } from '@/lib/goal.mjs';
import type { PoolClient } from 'pg';
import { getInbox } from '@/modules/today';
import { getCallList } from '@/modules/calls';
import { plain } from '@/lib/plain-words.mjs';
import { salesPeriod } from '@/lib/sales-period.mjs';
import { salesItem } from '@/lib/assistant.mjs';
import { listProducts } from '@/modules/products';
import { getSalesSummary } from '@/modules/profitability';
import { getKpiSummary, KPI_LABEL, KPI_DEF_FA, reasonFa, SECTION_META, type KpiSection } from '@/modules/kpi';
import { FLAG_FA } from '@/lib/ml/calendar.mjs';
import { actionsFor, contextualQuestion, comparisonWindows, questionParts, productTerm, reportEnd, wantsGuidance, guideTopic, periodDays, mergeActions, ruleAnswer, ruleIntent, speakable, SYSTEM_PROMPT, TOOL_NAMES, TOOLS } from '@/lib/assistant.mjs';

/**
 * «کیمیاگر» (POST /api/v1/assistant/chat): a question in, a short Persian answer out. The tools read what the app
 * already computed (today's inbox, the call list, till add-ons, dead stock, reorder points, segments) under the caller's
 * tenant; each runs in its own short transaction, so no database connection waits on the model. Nothing is written or
 * sent. Customers reach the model by first name only (no phone, no code); the rule mode stays on the server and shows
 * full names.
 *
 * Modes: «rules» answers from one tool without any external call (the default: ASSISTANT_LLM_ENABLED is off, there is no
 * ASSISTANT_API_KEY, or the model failed); «llm» lets the model pick the tools (function calling, at most 4 rounds).
 * The model: DeepSeek by default (deepseek-chat on https://api.deepseek.com); any OpenAI-compatible chat-completions
 * service works through ASSISTANT_BASE_URL / ASSISTANT_MODEL. Plain fetch, no SDK.
 */
export type Run = <T>(fn: (db: PoolClient) => Promise<T>) => Promise<T>;
export interface ChatTurn { role: 'user' | 'assistant'; text: string }
export interface ChatAction { label: string; href: string }
export interface ChatAnswer { reply: string; speak: { text: string; lang: 'fa-IR' }; mode: 'llm' | 'rules'; tools: string[]; actions: ChatAction[]; fallback_reason?: string }

const first = (name: string | null | undefined) => (name ?? '').trim().split(/\s+/)[0] || 'مشتری';
const MAX_ROUNDS = 4;

const metricAliases: Record<string, RegExp> = {
  campaign_roi: /بازده کمپین|سودآوری کمپین|بازگشت هزینه کمپین/,
  retention_rate: /نگهداشت/, repeat_purchase_rate: /نرخ بازگشت مشتری/,
  cac: /هزینه جذب/, inventory_turnover: /گردش موجودی/,
  delivery_rate: /نرخ تحویل/, second_purchase_rate: /نرخ خرید دوم/,
};
function metricMatch(key: string, label: string, question: string) {
  return plain(question).includes(label) || metricAliases[key]?.test(question);
}

/** Each tool: a compact JSON. forModel: what leaves for the model carries customers' first names only. */
export async function runTool(run: Run, name: string, asOf: string, forModel = false, question = ''): Promise<Record<string, unknown>> {
  switch (name) {
    case 'business_guidance':
      return { allowed: wantsGuidance(question), instruction: 'اگر درخواست راهنمایی عمومی است، یک پیشنهاد عملی با برچسب «پیشنهاد عمومی» بده. درباره داده یا نتیجه فروشگاه ادعایی نکن.' };
    case 'product_sales': {
      const term = salesItem(question);
      if (!term) return { options: [] };
      const period = salesPeriod(question, asOf, periodDays(question) ?? 30, reportEnd(question, asOf));
      return run(async db => {
        const matches = await listProducts(db, term.replace(/[\\%_]/g, '\\$&'), true);
        const exact = matches.filter(p => p.sku.toLowerCase() === term.toLowerCase() || p.name === term);
        const candidates = exact.length ? exact : matches;
        if (candidates.length !== 1) return { options: candidates.slice(0, 5).map(p => p.name + ' (' + p.sku + ')') };
        const p = candidates[0];
        const { rows } = await db.query(`SELECT coalesce(sum(it.quantity), 0) AS units,
          coalesce(sum(it.quantity * it.unit_price - it.discount_amount), 0) AS revenue
          FROM public.invoice_items it JOIN public.v_valid_invoices i ON (it.seller_id,it.invoice_id)=(i.seller_id,i.id)
          WHERE it.product_id=$1 AND i.status='completed' AND i.purchased_at >= app.day_start($2::date)
          AND i.purchased_at < app.day_start($3::date)`, [p.id, period.start, period.end]);
        return { product: p.name + ' (' + p.sku + ')', label: period.label, ...rows[0] };
      });
    }
    case 'product_lookup': {
      const term = productTerm(question);
      if (!term) return { term: null, products: [] };
      return run(async db => {
        const matches = await listProducts(db, term.replace(/[\\%_]/g, '\\$&'), false);
        const exact = matches.filter(p => p.name === term || p.sku.toLowerCase() === term.toLowerCase());
        const products = (exact.length ? exact : matches).slice(0, 5).map(({name, sku, sale_price, on_hand}) => ({name, sku, sale_price, on_hand}));
        return { term, products };
      });
    }
    case 'product_ranking': {
      const by = /سود/.test(question) ? 'profit' : /مبلغ|درآمد|ریال|تومان/.test(question) ? 'revenue' : 'units';
      const { days, end, label } = salesPeriod(question, asOf, periodDays(question) ?? 30, reportEnd(question, asOf));
      return run(async db => {
        const { rows } = await db.query(`SELECT p.name, sum(it.quantity) AS units,
            sum(it.quantity * it.unit_price - it.discount_amount) AS revenue, sum(it.net_profit) AS profit
          FROM public.v_valid_invoices i JOIN public.invoice_items it ON (it.seller_id, it.invoice_id) = (i.seller_id, i.id)
          JOIN public.products p ON (p.seller_id, p.id) = (it.seller_id, it.product_id)
          WHERE i.status = 'completed' AND i.purchased_at >= app.day_start($1::date - $2::integer)
            AND i.purchased_at < app.day_start($1::date)
          GROUP BY p.id, p.name ORDER BY ${by} DESC NULLS LAST, p.id LIMIT 5`, [end, days]);
        return { days, end, by, products: rows, basis: label + ' · اقلام فاکتورهای تکمیل‌شده' };
      });
    }
    case 'app_guide': return guideTopic(question);
    case 'sales_report':
      return run(async db => {
        // The report's upper boundary is exclusive; include today's invoices only when asked.
        const period = salesPeriod(question, asOf, periodDays(question) ?? 30, reportEnd(question, asOf));
        const end = period.end;
        const { as_of, days, current, previous, top_categories } = await getSalesSummary(db, end, period.days);
        const windows = comparisonWindows(question);
        if (windows && windows[1] !== null) {
          const other = await getSalesSummary(db, end, windows[1]);
          return { as_of, days, current, previous: other.current, windows };
        }
        return { as_of, days, current, previous, basis: 'کل فروشگاه · ' + period.label + ' · فاکتورهای ثبت‌شده، مقایسه با بازه هم‌طول پیشین', top_categories: top_categories?.slice(0, 5) };
      });
    case 'performance':
      return run(async db => {
        const period = salesPeriod(question, asOf, periodDays(question) ?? 30, reportEnd(question, asOf));
        const summary = await getKpiSummary(db, period.end, period.days);
        const all = (Object.keys(SECTION_META) as KpiSection[]).flatMap(section =>
          Object.entries(summary[section]).map(([key, metric]) => {
            const qualified = section + '.' + key;
            const label = KPI_LABEL[qualified] ?? KPI_LABEL[key] ?? key;
            const number = Number(metric.value);
            const percent = metric.unit === 'ratio' && key !== 'campaign_roi';
            const units: Record<string, string> = { toman: 'تومان', ratio: 'برابر', days: 'روز', hours: 'ساعت', items: 'قلم', units_per_day: 'در روز', ms: 'میلی‌ثانیه', score_0_100: 'از ۱۰۰' };
            const display = metric.available && metric.value != null && Number.isFinite(number)
              ? (percent ? number * 100 : number).toLocaleString('fa-IR', { maximumFractionDigits: 2 }) + ' ' + (percent ? 'درصد' : units[metric.unit ?? ''] ?? '')
              : reasonFa(metric.reason) || 'داده کافی برای محاسبه ثبت نشده';
            return { key, label, display: display.trim(), definition: KPI_DEF_FA[qualified] ?? KPI_DEF_FA[key] };
          }));
        const matches = all.filter(item => metricMatch(item.key, item.label, question));
        const topic = /کمپین/.test(question) ? 'کمپین' : /رفرال|معرفی دوستان/.test(question) ? 'معرفی' : '';
        const items = matches.length ? matches : topic ? all.filter(item => item.label.includes(topic)) : forModel ? all : [];
        return { days: summary.days, period: summary.period, activity_period: summary.activity_period, items };
      });
    case 'single_purchase':
      return run(async db => {
        const { rows } = await db.query(`SELECT c.first_name, c.last_name, count(*) OVER () AS total
          FROM public.customers c JOIN (
            SELECT seller_id, customer_id FROM public.v_valid_invoices
            WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < app.day_start($1::date)
            GROUP BY seller_id, customer_id HAVING count(*) = 1
          ) one ON one.seller_id = c.seller_id AND one.customer_id = c.id
          ORDER BY c.id LIMIT 5`, [asOf]);
        return { as_of: asOf, total: Number(rows[0]?.total ?? 0), names: rows.map(row =>
          (forModel ? row.first_name : [row.first_name, row.last_name].filter(Boolean).join(' ')) || 'مشتری بدون نام') };
      });
    case 'today_tasks':
      return run(async (db) => ({
        tasks: (await getInbox(db, asOf)).slice(0, 5).map((i) => ({ title: i.title, kind: i.kind, expected_net_profit: i.expectedProfit, needs_your_ok: i.decidable, link: i.link })),
      }));
    case 'who_to_call':
      return run(async (db) => ({
        // the phone (for the «call» link) stays on the server: the model gets first names only
        customers: (await getCallList(db, asOf)).map((c) => ({ name: forModel ? first(c.name) : c.name, days_since: c.days_since, usual_days: c.usual_days,
          favourite: c.favourite, year_profit: c.year_profit, ...(forModel ? {} : { phone: c.phone }) })),
      }));
    case 'what_to_sell':
      return run(async (db) => {
        const addons = (await db.query(`SELECT a.name AS with, r.name AS product, round(r.confidence * 100) AS share_pct, round(r.unit_profit) AS unit_profit
            FROM public.till_addon_rules() r JOIN public.products a ON a.id = r.antecedent_id
           ORDER BY r.confidence * r.unit_profit DESC LIMIT 3`)).rows;
        const dead = (await db.query(`SELECT product_name AS product, on_hand FROM public.inventory_intelligence($1::date)
           WHERE is_dead_stock AND on_hand > 0 ORDER BY on_hand DESC LIMIT 3`, [asOf])).rows;
        return { addons, dead_stock: dead, rule: 'add-ons without discount; dead stock: show it, the stepped markdown plan is on /pricing' };
      });
    case 'what_to_order':
      return run(async (db) => ({
        calculated: (await db.query('SELECT EXISTS (SELECT 1 FROM public.product_reorder_points) AS ready')).rows[0].ready,
        products: (await db.query(`SELECT p.name AS product, r.order_qty, r.on_hand, r.reorder_point, r.evidence -> 'calendar_effects' AS effects
            FROM public.product_reorder_points r JOIN public.products p ON p.seller_id = r.seller_id AND p.id = r.product_id
           WHERE r.order_qty > 0 ORDER BY r.order_qty DESC LIMIT 5`)).rows.map((r) => ({
          product: r.product, order_qty: r.order_qty, on_hand: r.on_hand, reorder_point: r.reorder_point,
          events: ((r.effects ?? []) as { flag: string }[]).map((e) => FLAG_FA[e.flag] ?? e.flag) })),
      }));
    case 'customer_segments':
      return run(async (db) => {
        const rfm = (await db.query('SELECT segment, count(*)::int AS n FROM public.customer_rfm_fast($1::date) GROUP BY 1', [asOf])).rows;
        const ms = (await db.query('SELECT market_segment, count(*)::int AS n FROM public.customer_market_segments GROUP BY 1')).rows;
        const get = (rows: { n: number }[], k: string, f: string) => (rows as Record<string, unknown>[]).find((x) => x[f] === k)?.n ?? 0;
        return {
          segments: { vip: get(rfm, 'VIP', 'segment'), at_risk: get(rfm, 'At Risk', 'segment'), churned: get(rfm, 'Churned', 'segment'), new: get(rfm, 'New', 'segment') },
          market: { local: get(ms, 'local', 'market_segment'), tourist: get(ms, 'tourist', 'market_segment'), wholesaler: get(ms, 'wholesaler', 'market_segment') },
        };
      });
    default:
      throw new Error(`unknown tool ${name}`);
  }
}

/** What leaves for the model: customers by first name only, without phone or links (the same as runTool(…, true)). */
export function modelView(name: string, r: Record<string, unknown>): Record<string, unknown> {
  if (name === 'who_to_call') {
    return { customers: ((r.customers ?? []) as Record<string, unknown>[]).map(({ phone: _p, ...c }) => ({ ...c, name: first(c.name as string) })) };
  }
  if (name === 'today_tasks') return { tasks: ((r.tasks ?? []) as Record<string, unknown>[]).map(({ link: _l, ...t }) => t) };
  return r;
}

async function answerByRules(run: Run, message: string, asOf: string, reason?: string): Promise<ChatAnswer> {
  const namedMetric = Object.entries(KPI_LABEL).some(([key, label]) => metricMatch(key, label, message));
  const intent = ruleIntent(message);
  const tool = namedMetric && ['clarify', 'performance', 'customer_segments', 'what_to_order', 'what_to_sell'].includes(intent) ? 'performance' : intent;
  const readsData = !['clarify', 'general_advice'].includes(tool);
  const r = !readsData ? {} : await runTool(run, tool, asOf, false, message);
  const reply = [r.basis, ruleAnswer(tool, r, message)].filter(Boolean).join('\n');
  return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: readsData ? [tool] : [], actions: actionsFor(tool, r),
    ...(reason ? { fallback_reason: reason } : {}) };
}

export const llmEnabled = (env = process.env) => env.ASSISTANT_LLM_ENABLED === 'true' && !!env.ASSISTANT_API_KEY;

// OpenAI-compatible chat completions (DeepSeek's API shape)
interface ToolCall { id: string; type: 'function'; function: { name: string; arguments: string } }
type Msg =
  | { role: 'system' | 'user'; content: string }
  | { role: 'assistant'; content: string | null; tool_calls?: ToolCall[] }
  | { role: 'tool'; tool_call_id: string; content: string };
interface Completion { choices?: { finish_reason: string; message: { content: string | null; tool_calls?: ToolCall[] } }[] }
class ModelError extends Error { constructor(public status: number | null) { super(`model ${status ?? 'network'}`); } }

const FUNCTIONS = TOOLS.map((t) => ({ type: 'function' as const, function: { name: t.name, description: t.description, parameters: t.parameters } }));

async function complete(messages: Msg[], env = process.env): Promise<Completion> {
  const base = (env.ASSISTANT_BASE_URL || 'https://api.deepseek.com').replace(/\/$/, '');
  let res: Response;
  try {
    res = await fetch(`${base}/chat/completions`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: `Bearer ${env.ASSISTANT_API_KEY}` },
      body: JSON.stringify({ model: env.ASSISTANT_MODEL || 'deepseek-chat', messages, tools: FUNCTIONS, tool_choice: 'auto', temperature: 0.3, max_tokens: 600 }),
      signal: AbortSignal.timeout(20_000),
    });
  } catch {
    throw new ModelError(null);
  }
  if (!res.ok) throw new ModelError(res.status);
  return (await res.json()) as Completion;
}

/** One question (with up to the last 6 turns as context) -> a short answer. */
export async function answer(run: Run, message: string, history: ChatTurn[], asOf: string): Promise<ChatAnswer> {
  const parts = questionParts(message);
  if (parts.length > 1) {
    const replies: ChatAnswer[] = [];
    for (const part of parts) replies.push(await answer(run, part, history, asOf));
    const reply = replies.map((item, i) => parts[i] + '؟\n' + item.reply).join('\n\n');
    return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: replies.some(r => r.mode === 'llm') ? 'llm' : 'rules',
      actions: mergeActions(replies.map(r => r.actions)), tools: [...new Set(replies.flatMap(r => r.tools))] };
  }
  const question = contextualQuestion(message, history);
  if (/هدف/.test(question) && /فروش|درآمد|سود|چقدر مانده|چقدر مونده|پیشرفت/.test(question) && !wantsGuidance(question)) {
    const months = /(?:۱۲|12|دوازده)\s*ماه/.test(question) ? 12 : /(?:۶|6|شش)\s*ماه/.test(question) ? 6 : /(?:۳|3|سه)\s*ماه/.test(question) ? 3 : null;
    const s = await run(async db => months ? (await getGoalPlan(db, asOf, [months]))[0] : getActiveGoal(db, asOf, 3));
    const line = (label: string, actual: number, target: number | null) =>
      label + ' ' + toman(actual) + (target === null ? '؛ هدف ثبت نشده است.' : ' از ' + toman(target) + ' (' + pct(actual * 100 / target) + '). ' +
        (actual >= target ? 'به هدف رسیدید.' : toman(target - actual) + ' تا هدف مانده است.'));
    const reply = [s.name, line('درآمد فروش', s.revenue.actual, s.revenue.target),
      line('سود ثبت‌شده', s.profit_so_far, s.goal ? Number(s.goal.target) : null),
      s.revenue.covered !== null && s.revenue.covered < 100 ? 'بهای خرید مثبت برای همه اقلام در ' + pct(s.revenue.covered) + ' مبلغ فروش ثبت شده است.' : ''].filter(Boolean).join('\n');
    return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: ['goal_progress'], actions: [{ label: 'هدف درآمد و سود', href: '/goal?h=' + s.horizon }] };
  }
  if (periodDays(question) === null || comparisonWindows(question)?.includes(null)) {
    const reply = 'بازه را بین ۱ تا ۳۶۶ روز مشخص کن.';
    return { reply, speak: { text: reply, lang: 'fa-IR' }, mode: 'rules', tools: [], actions: [] };
  }
  if (!llmEnabled() || salesItem(question)) return answerByRules(run, question, asOf);
  const messages: Msg[] = [
    { role: 'system', content: SYSTEM_PROMPT },
    ...history.slice(-6).map((t) => ({ role: t.role, content: t.text }) as Msg),
    { role: 'user', content: message },
  ];
  const used: string[] = [];
  const acts: ChatAction[][] = [];
  try {
    for (let round = 0; round < MAX_ROUNDS; round++) {
      const choice = (await complete(messages)).choices?.[0];
      if (!choice) return answerByRules(run, question, asOf, 'empty_answer');
      const calls = choice.message.tool_calls ?? [];
      if (!calls.length) {
        const reply = (choice.message.content ?? '').trim();
        if (!used.length || !reply || choice.finish_reason === 'content_filter') return answerByRules(run, question, asOf, reply ? 'model_declined' : 'empty_answer');
        return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'llm', tools: used, actions: mergeActions(acts) };
      }
      messages.push({ role: 'assistant', content: choice.message.content ?? null, tool_calls: calls });
      for (const call of calls) {
        // every tool takes no arguments: whatever the model sends in them is ignored
        if (call.function.name === 'business_guidance' && !wantsGuidance(question)) {
          return answerByRules(run, question, asOf);
        }
        if (!TOOL_NAMES.includes(call.function.name)) {
          messages.push({ role: 'tool', tool_call_id: call.id, content: JSON.stringify({ error: 'unknown tool' }) });
          continue;
        }
        used.push(call.function.name);
        // read once: the links come from the full result (the phone stays on the server), the model gets its own view
        const full = await runTool(run, call.function.name, asOf, ['performance', 'single_purchase'].includes(call.function.name), question);
        acts.push(actionsFor(call.function.name, full));
        messages.push({ role: 'tool', tool_call_id: call.id, content: JSON.stringify(modelView(call.function.name, full)) });
      }
    }
    return answerByRules(run, question, asOf, 'too_many_rounds');
  } catch (e) {
    if (e instanceof ModelError) {
      console.warn(`[assistant] model unavailable (${e.status ?? 'network'}): falling back to rules`);
      return answerByRules(run, question, asOf, e.status === 429 ? 'model_rate_limited' : 'model_unavailable');
    }
    throw e;
  }
}
