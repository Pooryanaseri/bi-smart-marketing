import 'server-only';
import type { PoolClient } from 'pg';
import { getInbox } from '@/modules/today';
import { getCallList } from '@/modules/calls';
import { FLAG_FA } from '@/lib/ml/calendar.mjs';
import { actionsFor, mergeActions, ruleAnswer, ruleIntent, speakable, SYSTEM_PROMPT, TOOL_NAMES, TOOLS } from '@/lib/assistant.mjs';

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

/** Each tool: a compact JSON. forModel: what leaves for the model carries customers' first names only. */
export async function runTool(run: Run, name: string, asOf: string, forModel = false): Promise<Record<string, unknown>> {
  switch (name) {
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
  const tool = ruleIntent(message);
  const r = await runTool(run, tool, asOf);
  const reply = ruleAnswer(tool, r);
  return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: [tool], actions: actionsFor(tool, r),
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
  if (!llmEnabled()) return answerByRules(run, message, asOf);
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
      if (!choice) return answerByRules(run, message, asOf, 'empty_answer');
      const calls = choice.message.tool_calls ?? [];
      if (!calls.length) {
        const reply = (choice.message.content ?? '').trim();
        if (!reply || choice.finish_reason === 'content_filter') return answerByRules(run, message, asOf, reply ? 'model_declined' : 'empty_answer');
        return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'llm', tools: used, actions: mergeActions(acts) };
      }
      messages.push({ role: 'assistant', content: choice.message.content ?? null, tool_calls: calls });
      for (const call of calls) {
        // every tool takes no arguments: whatever the model sends in them is ignored
        if (!TOOL_NAMES.includes(call.function.name)) {
          messages.push({ role: 'tool', tool_call_id: call.id, content: JSON.stringify({ error: 'unknown tool' }) });
          continue;
        }
        used.push(call.function.name);
        // read once: the links come from the full result (the phone stays on the server), the model gets its own view
        const full = await runTool(run, call.function.name, asOf);
        acts.push(actionsFor(call.function.name, full));
        messages.push({ role: 'tool', tool_call_id: call.id, content: JSON.stringify(modelView(call.function.name, full)) });
      }
    }
    return answerByRules(run, message, asOf, 'too_many_rounds');
  } catch (e) {
    if (e instanceof ModelError) {
      console.warn(`[assistant] model unavailable (${e.status ?? 'network'}): falling back to rules`);
      return answerByRules(run, message, asOf, e.status === 429 ? 'model_rate_limited' : 'model_unavailable');
    }
    throw e;
  }
}
