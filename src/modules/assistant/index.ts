import 'server-only';
import Anthropic from '@anthropic-ai/sdk';
import type { PoolClient } from 'pg';
import { getInbox } from '@/modules/today';
import { getCalls } from '@/modules/calls';
import { FLAG_FA } from '@/lib/ml/calendar.mjs';
import { ruleAnswer, ruleIntent, speakable, SYSTEM_PROMPT, TOOL_NAMES, TOOLS } from '@/lib/assistant.mjs';

/**
 * «دستیار پیشخوان» (POST /api/v1/assistant/chat): a question in, a short Persian answer out. The tools read what the app
 * already computed (today's inbox, the call list, till add-ons, dead stock, reorder points, segments) under the caller's
 * tenant; each runs in its own short transaction, so no database connection waits on the model. Nothing is written or
 * sent. Customers reach the model by first name only (no phone, no code); the rule mode stays on the server and shows
 * full names.
 *
 * Modes: «rules» answers from one tool without any external call (the default: ASSISTANT_LLM_ENABLED is off, there is no
 * ANTHROPIC_API_KEY, or the model failed or declined); «llm» lets Claude pick the tools (manual loop, at most 4 rounds).
 */
export type Run = <T>(fn: (db: PoolClient) => Promise<T>) => Promise<T>;
export interface ChatTurn { role: 'user' | 'assistant'; text: string }
export interface ChatAnswer { reply: string; speak: { text: string; lang: 'fa-IR' }; mode: 'llm' | 'rules'; tools: string[]; fallback_reason?: string }

const first = (name: string | null | undefined) => (name ?? '').trim().split(/\s+/)[0] || 'مشتری';
const MAX_ROUNDS = 4;

/** Each tool: a compact JSON. forModel: what leaves for the model carries customers' first names only. */
export async function runTool(run: Run, name: string, asOf: string, forModel = false): Promise<Record<string, unknown>> {
  switch (name) {
    case 'today_tasks':
      return run(async (db) => ({
        tasks: (await getInbox(db, asOf)).slice(0, 5).map((i) => ({ title: i.title, kind: i.kind, expected_net_profit: i.expectedProfit, needs_your_ok: i.decidable })),
      }));
    case 'who_to_call':
      return run(async (db) => ({
        customers: (await getCalls(db, asOf)).list.map((c) => ({ name: forModel ? first(c.name) : c.name, days_since: c.days_since, usual_days: c.usual_days, favourite: c.favourite, year_profit: c.year_profit })),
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

async function answerByRules(run: Run, message: string, asOf: string, reason?: string): Promise<ChatAnswer> {
  const tool = ruleIntent(message);
  const reply = ruleAnswer(tool, await runTool(run, tool, asOf));
  return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: [tool], ...(reason ? { fallback_reason: reason } : {}) };
}

export const llmEnabled = (env = process.env) => env.ASSISTANT_LLM_ENABLED === 'true' && !!env.ANTHROPIC_API_KEY;

/** One question (with up to the last 6 turns as context) -> a short answer. */
export async function answer(run: Run, message: string, history: ChatTurn[], asOf: string): Promise<ChatAnswer> {
  if (!llmEnabled()) return answerByRules(run, message, asOf);
  const client = new Anthropic({ timeout: 20_000, maxRetries: 1 });
  const messages: Anthropic.MessageParam[] = [
    ...history.slice(-6).map((t) => ({ role: t.role, content: t.text }) as Anthropic.MessageParam),
    { role: 'user', content: message },
  ];
  const used: string[] = [];
  try {
    for (let round = 0; round < MAX_ROUNDS; round++) {
      const response = await client.messages.create({
        model: process.env.ASSISTANT_MODEL || 'claude-haiku-5-5',
        max_tokens: 4000,
        output_config: { effort: 'low' },   // a counter-side answer: fast and short
        system: SYSTEM_PROMPT,
        tools: TOOLS as Anthropic.Tool[],
        messages,
      });
      if (response.stop_reason === 'refusal') return answerByRules(run, message, asOf, 'model_declined');
      if (response.stop_reason !== 'tool_use') {
        const reply = response.content.filter((b): b is Anthropic.TextBlock => b.type === 'text').map((b) => b.text).join('\n').trim();
        if (!reply) return answerByRules(run, message, asOf, 'empty_answer');
        return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'llm', tools: used };
      }
      messages.push({ role: 'assistant', content: response.content });
      const results: Anthropic.ToolResultBlockParam[] = [];
      for (const block of response.content) {
        if (block.type !== 'tool_use') continue;
        if (!TOOL_NAMES.includes(block.name)) {
          results.push({ type: 'tool_result', tool_use_id: block.id, content: 'unknown tool', is_error: true });
          continue;
        }
        used.push(block.name);
        results.push({ type: 'tool_result', tool_use_id: block.id, content: JSON.stringify(await runTool(run, block.name, asOf, true)) });
      }
      messages.push({ role: 'user', content: results });
    }
    return answerByRules(run, message, asOf, 'too_many_rounds');
  } catch (e) {
    if (e instanceof Anthropic.APIError) {
      console.warn(`[assistant] model unavailable (${e.status ?? 'network'}): falling back to rules`);
      return answerByRules(run, message, asOf, e instanceof Anthropic.RateLimitError ? 'model_rate_limited' : 'model_unavailable');
    }
    throw e;
  }
}
