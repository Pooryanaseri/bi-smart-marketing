import { revenuePath, revenueScenarios } from '@/lib/revenue-path.mjs';
import { guidanceTopic, requestGuidance } from '@/lib/assistant-guidance.mjs';
import 'server-only';
import { getGoalRestock } from '@/modules/goals/restock';
import { goalGap, goalDecisionContext } from '@/modules/goals/decision-review';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import { getContactSales } from '@/modules/goals/contact-sales';
import { describeMarketingEffect, getHoldoutEffect, getScoreboard, repeatCampaignSummary, getCampaignEfficiency, campaignEfficiencySummary } from '@/modules/uplift';
import { getActiveGoal, getGoalPlan } from '@/modules/goals';
import { toman } from '@/lib/explain.mjs';
import { HORIZONS, HORIZON_FA, pct, revenueFollowUp } from '@/lib/goal.mjs';
import type { PoolClient } from 'pg';
import { ownerAction, ownerDay } from '@/modules/acquisition/owner-day';
import { businessToday } from '@/lib/as-of';
import { getCustomerOverview } from '@/modules/customer-intelligence';
import { getInbox } from '@/modules/today';
import { getCallList } from '@/modules/calls';
import { plain } from '@/lib/plain-words.mjs';
import { salesPeriod } from '@/lib/sales-period.mjs';
import { restockRequest, portfolioRequest, requestedGoalMonths, salesItem } from '@/lib/assistant.mjs';
import { listProducts } from '@/modules/products';
import { getSalesSummary } from '@/modules/profitability';
import { getKpiSummary, KPI_LABEL, KPI_DEF_FA, reasonFa, SECTION_META, type KpiSection } from '@/modules/kpi';
import { FLAG_FA } from '@/lib/ml/calendar.mjs';
import { actionsFor, contextualQuestion, comparisonWindows, questionParts, productTerm, reportEnd, wantsGuidance, guideTopic, periodDays, mergeActions, ruleAnswer, ruleIntent, speakable } from '@/lib/assistant.mjs';

/** Store facts are rendered locally. Only predefined general advice topics may leave the server. */
export type Run = <T>(fn: (db: PoolClient) => Promise<T>) => Promise<T>;
export interface ChatTurn { role: 'user' | 'assistant'; text: string }
export interface ChatAction { label: string; href: string }
export interface ChatAnswer { reply: string; speak: { text: string; lang: 'fa-IR' }; mode: 'llm' | 'rules'; tools: string[]; actions: ChatAction[]; fallback_reason?: string }

const metricAliases: Record<string, RegExp> = {
  campaign_roi: /بازده کمپین|سودآوری کمپین|بازگشت هزینه کمپین/,
  retention_rate: /نگهداشت/, repeat_purchase_rate: /نرخ بازگشت مشتری/,
  cac: /هزینه جذب/, inventory_turnover: /گردش موجودی/,
  delivery_rate: /نرخ تحویل/, second_purchase_rate: /نرخ خرید دوم/,
};
function metricMatch(key: string, label: string, question: string) {
  return plain(question).includes(label) || metricAliases[key]?.test(question);
}

/** A compact local result scoped to the current seller. */
export async function runTool(run: Run, name: string, asOf: string, question = ''): Promise<Record<string, unknown>> {
  switch (name) {
    case 'business_guidance':
      return { allowed: wantsGuidance(question), instruction: 'اگر درخواست راهنمایی عمومی است، یک پیشنهاد عملی با برچسب «پیشنهاد عمومی» بده. درباره داده یا نتیجه فروشگاه ادعایی نکن.' };
    case 'customer_ranking': {
      const period = salesPeriod(question, asOf, periodDays(question) ?? 30, reportEnd(question, asOf));
      const count = /تکرار|تعداد/.test(question), profit = /سود/.test(question);
      const measure = count ? 'count(*)' : profit ? 'sum(i.net_profit)' : 'sum(i.total_amount)';
      return run(async db => {
        const {rows} = await db.query(`SELECT coalesce(nullif(trim(concat_ws(' ',c.first_name,c.last_name)),''),c.code) AS name,
          ${measure} AS value FROM public.v_valid_invoices i
          JOIN public.customers c ON (c.seller_id,c.id)=(i.seller_id,i.customer_id)
          WHERE i.status='completed' AND i.purchased_at >= app.day_start($1::date) AND i.purchased_at < app.day_start($2::date)
          GROUP BY c.id ORDER BY value DESC NULLS LAST,c.id LIMIT 3`, [period.start,period.end]);
        return {customers: rows,label: period.label, metric: count ? 'تعداد فاکتور' : profit ? 'سود ثبت‌شده فاکتورها' : 'مبلغ نهایی فاکتورها', unit: count ? 'فاکتور' : 'تومان'};
      });
    }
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
            sum(it.quantity * it.unit_price - it.discount_amount) AS revenue, sum(it.net_profit) AS profit, bool_and(coalesce(it.cost_price,0) > 0) AS costs_complete
          FROM public.v_valid_invoices i JOIN public.invoice_items it ON (it.seller_id, it.invoice_id) = (i.seller_id, i.id)
          JOIN public.products p ON (p.seller_id, p.id) = (it.seller_id, it.product_id)
          WHERE i.status = 'completed' AND i.purchased_at >= app.day_start($1::date - $2::integer)
            AND i.purchased_at < app.day_start($1::date)
          GROUP BY p.id, p.name ORDER BY ${by} DESC NULLS LAST, p.id LIMIT 5`, [end, days]);
        return { days, end, by, products: rows, basis: label + ' · مبلغ و سود اقلام پس از تخفیف ردیف و پیش از تخصیص تخفیف فاکتور و اعتبار کیف پول' };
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
        const costNote = /سود/.test(question) ? await db.query(`
          SELECT count(*) FILTER (WHERE NOT EXISTS (
            SELECT 1 FROM public.invoice_items it WHERE (it.seller_id,it.invoice_id)=(i.seller_id,i.id))
            OR EXISTS (SELECT 1 FROM public.invoice_items it WHERE (it.seller_id,it.invoice_id)=(i.seller_id,i.id)
              AND coalesce(it.cost_price,0)<=0))::int AS incomplete
          FROM public.v_valid_invoices i WHERE i.status='completed' AND i.purchased_at >= app.day_start($1::date - $2::integer)
            AND i.purchased_at < app.day_start($1::date)`, [end, windows?.[1] ? Math.max(period.days, windows[1]) : 2 * period.days]) : null;
        const warning = costNote?.rows[0].incomplete ? 'بهای خرید برخی اقلام در بازه‌های مقایسه ناقص است؛ سود ثبت‌شده ممکن است بیش‌برآورد باشد.' : '';
        if (windows && windows[1] !== null) {
          const other = await getSalesSummary(db, end, windows[1]);
          return { as_of, days, current, previous: other.current, windows, basis: warning };
        }
        return { as_of, days, current, previous, basis: warning + ' کل فروشگاه · مبلغ نهایی فاکتورها · ' + period.label + ' · فاکتورهای ثبت‌شده، مقایسه با بازه هم‌طول پیشین', top_categories: top_categories?.slice(0, 5) };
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
        const items = matches.length ? matches : topic ? all.filter(item => item.label.includes(topic)) : [];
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
          [row.first_name, row.last_name].filter(Boolean).join(' ') || 'مشتری بدون نام') };
      });
    case 'today_tasks':
      return run(async db => {
        const inbox = (await getInbox(db, asOf)).map(i => ({
          title: i.title, kind: i.kind, expected_net_profit: i.expectedProfit, needs_your_ok: i.decidable, link: i.link,
        }));
        if (asOf !== businessToday() || !(await db.query(
          "select app.current_seller_role()='owner' and to_regclass('public.outreach_hosts') is not null ok"
        )).rows[0].ok) return { tasks: inbox.slice(0,5) };
        const choice = ownerAction((await ownerDay(db,asOf)).priority);
        const title = choice.summary ?? choice.title;
        if (!title) return { tasks: inbox.slice(0,5) };
        const rest = inbox.filter(i=>i.title!==title && i.link!=='/#daily');
        return { tasks: [{ title, kind:'daily', link:'/#daily' }, ...rest.slice(0,4)] };
      });
    case 'who_to_call':
      return run(async (db) => ({
        // the phone (for the «call» link) stays on the server: the model gets first names only
        customers: (await getCallList(db, asOf)).map((c) => ({ name: c.name, days_since: c.days_since, usual_days: c.usual_days,
          favourite: c.favourite, year_profit: c.year_profit, phone: c.phone })),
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
        ...(await db.query(`SELECT count(*) > 0 AS calculated, max(as_of)::text AS forecast_date,
          count(*) FILTER (WHERE as_of BETWEEN $1::date - 6 AND $1::date AND order_qty IS NOT NULL)::int AS assessed,
          count(*)::int AS total FROM public.product_reorder_points`, [asOf])).rows[0],
        products: (await db.query(`SELECT p.name AS product, r.order_qty, r.on_hand, r.reorder_point, r.evidence -> 'calendar_effects' AS effects
            FROM public.product_reorder_points r JOIN public.products p ON p.seller_id = r.seller_id AND p.id = r.product_id
           WHERE r.order_qty > 0 AND r.as_of BETWEEN $1::date - 6 AND $1::date ORDER BY r.order_qty DESC, p.id LIMIT 5`, [asOf])).rows.map((r) => ({
          product: r.product, order_qty: r.order_qty, on_hand: r.on_hand, reorder_point: r.reorder_point,
          events: ((r.effects ?? []) as { flag: string }[]).map((e) => FLAG_FA[e.flag] ?? e.flag) })),
      }));
    case 'customer_segments':
      return run(async (db) => {
        const overview = await getCustomerOverview(db, asOf, null, false);
        const rfm = overview.segments.map(s => ({segment:s.segment,n:s.customers}));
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
  const namedMetric = Object.entries(KPI_LABEL).some(([key, label]) => metricMatch(key, label, message));
  const intent = ruleIntent(message);
  const tool = namedMetric && ['clarify', 'performance', 'customer_segments', 'what_to_order', 'what_to_sell'].includes(intent) ? 'performance' : intent;
  const readsData = !['clarify', 'general_advice', 'customer_criterion'].includes(tool);
  const r = !readsData ? {} : await runTool(run, tool, asOf, message);
  const reply = [r.basis, ruleAnswer(tool, r, message)].filter(Boolean).join('\n');
  return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: readsData ? [tool] : [], actions: actionsFor(tool, r),
    ...(reason ? { fallback_reason: reason } : {}) };
}

export const llmEnabled = (env = process.env) => env.ASSISTANT_LLM_ENABLED === 'true' && !!env.ASSISTANT_API_KEY;

/** One question (with up to the last 6 turns as context) -> a short answer. */
export async function answer(run: Run, message: string, history: ChatTurn[], asOf: string, deadline = Date.now() + 8000): Promise<ChatAnswer> {
  const parts = questionParts(message);
  if (parts.length > 1) {
    const replies: ChatAnswer[] = [];
    for (const part of parts) replies.push(await answer(run, part, history, asOf, deadline));
    const reply = replies.map((item, i) => parts[i] + '؟\n' + item.reply).join('\n\n');
    return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: replies.some(r => r.mode === 'llm') ? 'llm' : 'rules',
      fallback_reason: replies.find(r => r.fallback_reason)?.fallback_reason, actions: mergeActions(replies.map(r => r.actions)), tools: [...new Set(replies.flatMap(r => r.tools))] };
  }
  const question = contextualQuestion(message, history);
  const repeatAsked = /(?:کدام|کدوم|چه نوع|چه) (?:نوع )?(?:کمپین|اقدام).*تکرار|کارنامه سود (?:هر نوع اقدام|کمپین)/.test(question);
  const byCost = /کمپین/.test(question) && /بودجه محدود|بازده هزینه|هر تومان هزینه/.test(question);
  if (repeatAsked || byCost) {
    const report = await run(async db => {
      const role = (await db.query('SELECT app.current_seller_role() AS role')).rows[0].role;
      if (!['owner','support'].includes(role)) return null;
      return byCost ? campaignEfficiencySummary(await getCampaignEfficiency(db)) : repeatCampaignSummary(await getScoreboard(db));
    });
    const reply = report ?? 'این گزارش در دسترس مالک فروشگاه و پشتیبان مجاز است.';
    return {reply,speak:{text:speakable(reply),lang:'fa-IR'},mode:'rules',tools:report ? [byCost ? 'campaign_cost_efficiency' : 'action_scoreboard'] : [],
      actions:report ? [{label:byCost ? 'مقایسه بازده هزینه کمپین‌ها' : 'کارنامه سود هر نوع اقدام',href:byCost ? '/uplift?view=efficiency#efficiency-h' : '/uplift?view=score#score-h'}] : []};
  }
  const purchase = restockRequest(question);
  const portfolio = portfolioRequest(message,history);
  const portfolioAsked = portfolio !== undefined;
  const contactsAsked = /هم.?پوشانی|فروش پس از تماس|مرجوعی پس از تماس|سهم بازاریابی|سهم کمپین|بازاریابی.{0,30}سود اضافه|سود اضافه.{0,30}بازاریابی/.test(question);
  const progressAsked = /هدف/.test(question) && /فروش|درآمد|سود|چقدر مانده|چقدر مونده|پیشرفت/.test(question);
  const months = portfolio ? portfolio.months : requestedGoalMonths(question);
  if ((purchase || portfolioAsked || contactsAsked || progressAsked) && months !== null && !HORIZONS.includes(months)) {
    const reply = 'هدف‌های فروشگاه برای دوره‌های ۳، ۶ و ۱۲ ماهه ثبت می‌شوند. دوره موردنظر را در صفحه هدف انتخاب کنید.';
    return { reply, speak: { text: reply, lang: 'fa-IR' }, mode: 'rules', tools: [], actions: [{ label: 'انتخاب دوره هدف', href: '/goal' }] };
  }
  const readGoal = (db: PoolClient) => months === null ? getActiveGoal(db,asOf) : getGoalPlan(db,asOf,[months]).then(([goal])=>goal);
  if (purchase) {
    const cash = purchase.cash;
    if (cash === null) {
      const reply = 'برای مقایسه سبد خرید، بودجه خرید کالا را با یک عدد و واحد پول بگو؛ مثلاً «با ۳ میلیون تومان چه کالایی بخرم؟».';
      return {reply,speak:{text:speakable(reply),lang:'fa-IR'},mode:'rules',tools:[],actions:[]};
    }
    const result = await run(async db => {
      const role = (await db.query('SELECT app.current_seller_role() AS role')).rows[0].role;
      if (!['owner','support'].includes(role)) return null;
      const goal = await readGoal(db);
      const {basket} = await getGoalRestock(db,asOf,cash,goalGap(goal).gap,goal.days_total-goal.days_elapsed);
      const summary = basket ? [
        basket.items.slice(0,5).map(x=>x.name+' · '+x.units.toLocaleString('fa-IR')+' واحد').join('، '),
        basket.items.length>5 ? 'فهرست کامل در صفحه تصمیم آمده است.' : '',
        'هزینه کل '+toman(basket.cost)+'، فروش احتمالی '+toman(basket.revenue)+'، پوشش فاصله درآمد '+toman(basket.coverage)+' و سود ناخالص احتمالی '+toman(basket.gross)+'.',
        'با فرض افت '+basket.downside.demandDropPercent.toLocaleString('fa-IR')+'٪ تقاضا، همین سبد '+toman(basket.downside.coverage)+' از فاصله درآمد را پوشش می‌دهد و '+toman(basket.downside.unsoldCost)+' از پول سفارش در کالای فروش‌نرفته می‌ماند.',
        basket.exact ? '' : 'این ترکیب تقریبی است.',
      ].filter(Boolean).join(' ') : cash===0 ? 'بودجه خرید صفر است.' : 'با این بودجه و فرصت فروش، سبد واجد شرایطی پیدا نشد.';
      return {reply:'هدف '+HORIZON_FA[goal.horizon]+' · بودجه خرید '+toman(cash)+'. '+summary,
        href:'/goal/decisions?h='+goal.horizon+'&purchase='+cash+'#purchase-goal'};
    });
    const reply = result?.reply ?? 'این گزارش در دسترس مالک فروشگاه و پشتیبان مجاز است.';
    return {reply,speak:{text:speakable(reply),lang:'fa-IR'},mode:'rules',tools:result ? ['goal_restock'] : [],
      actions:result ? [{label:'مشاهده سبد خرید و فرض‌های فروش',href:result.href}] : []};
  }
  const limits = portfolio ? portfolio.limits : {};
  if (!limits) {
    const reply = 'محدودیت‌ها را با عدد و واحد جداگانه بگو. مثلاً «کدام اقدام برای هدف شش ماهه با ۲۰ دقیقه وقت، بودجه ۳۰۰ هزار تومان و حداقل حاشیه سود ۱۵ درصد مناسب است؟»';
    return {reply,speak:{text:speakable(reply),lang:'fa-IR'},mode:'rules',tools:[],actions:[]};
  }
  if (portfolioAsked || contactsAsked) {
    const report = await run(async db => {
      const role = (await db.query("SELECT app.current_seller_role() AS role")).rows[0].role;
      if (!['owner','support'].includes(role)) return null;
      const goal = await readGoal(db);
      const period = 'دوره هدف ' + HORIZON_FA[goal.horizon] + '، ' + goal.name + '. ';
      if (portfolioAsked) {
        const {gap,inputs} = await goalDecisionContext(db,goal,limits.cash,limits.margin);
        const minutes = limits.minutes ?? inputs.minutes ?? 24, review = limits.review ?? 2;
        const selection = choosePortfolio(inputs.offers,{gap,capacity:Math.floor(minutes/review),
          budget:inputs.budget,minMargin:limits.margin ?? 0});
        const titles = inputs.offers.filter(o=>selection.ids.includes(o.id)).map(o=>o.title);
        const fa = (n: number) => n.toLocaleString('fa-IR');
        const assumptions = `وقت بررسی ${fa(minutes)} دقیقه، هر پیشنهاد ${fa(review)} دقیقه` +
          (Number.isFinite(inputs.budget) ? '، سقف هزینه '+fa(inputs.budget)+' تومان' : '') +
          (limits.margin !== undefined ? '، حداقل حاشیه سود '+fa(limits.margin)+' درصد' : '') + '. ';
        const result = titles.length ? 'اولویت بررسی: ' +
          titles.join('، ') + '. درآمد برآوردی ' + toman(selection.revenue) + ' و سود برآوردی ' + toman(selection.profit) + '.'
          : inputs.messagingEnabled ? 'با وقت، بودجه و پیشنهادهای فعلی ترکیب واجد شرایطی پیدا نشد.'
          : 'ارسال پیام بازاریابی برای فروشگاه خاموش است. درآمدی از این مسیر در برنامه امروز منظور نشده است.';
        return {reply:period + assumptions + result,horizon:goal.horizon};
      }
      const ledger = await getContactSales(db,goal.month_start,asOf);
      const effect = await getHoldoutEffect(db,asOf,30);
      const touched = ledger.filter(row => row.kind !== 'none');
      const observed = touched.reduce((sum,row) => sum + row.revenue,0);
      const shared = ledger.find(row => row.kind === 'overlap');
      const returns = touched.reduce((sum,row) => sum + row.returned,0);
      const returnedValue = touched.reduce((sum,row) => sum + row.returned_value,0);
      const handling = touched.every(row=>row.return_handling!==null)
        ? toman(touched.reduce((sum,row)=>sum+(row.return_handling ?? 0),0)) : 'نامشخص (تعرفه ثبت نشده)';
      const result = `از ${goal.month_start} تا ${asOf}، ${toman(observed)} فروش پس از یک یا چند تماس ثبت شده است. از این مبلغ ${toman(shared?.revenue ?? 0)} چند تماس پیش از خرید داشته است. سهم درآمد هر اقدام به‌تنهایی مشخص نیست. ` +
        `از خریدهای همین دوره پس از تماس، ${returns.toLocaleString('fa-IR')} فاکتور اکنون مرجوع شده است. ارزش کالای مرجوعی ${toman(returnedValue)} و هزینه برآوردی حمل برگشت و رسیدگی ${handling} است. ` +
        describeMarketingEffect(effect);
      return {reply:period + result,horizon:goal.horizon};
    });
    const reply = report?.reply ?? 'این گزارش در دسترس مالک فروشگاه و پشتیبان مجاز است.';
    const tools = portfolioAsked ? ['goal_portfolio'] : ['contact_sales','holdout_effect'];
    const params = new URLSearchParams({h:String(report?.horizon ?? '')});
    for (const [key,value] of Object.entries(limits)) params.set(key,String(value));
    return { reply, speak: {text:speakable(reply),lang:'fa-IR'}, mode:'rules', tools:report ? tools : [],
      actions:report ? [{label:portfolioAsked ? 'تغییر محدودیت‌ها و بررسی پیشنهادها' : 'مشاهده نتیجه و محدودیت‌های سنجش',href:'/goal/decisions?'+params}, ...(!portfolioAsked ? [{label:'کارنامه سود هر نوع اقدام',href:'/uplift?view=score#score-h'}] : [])] : [] };
  }
  if (progressAsked) {
    const s = await run(readGoal);
    const path = revenuePath(s.revenue, s.days_elapsed, s.days_total);
    const scenarioAsked = /پیش.?بینی|پایان دوره|سرعت فروش|اگر.*فروش|با این روند/.test(question);
    const scenarios = scenarioAsked && revenueScenarios(s.revenue, s.days_elapsed, s.days_total);
    const next = revenueFollowUp(path, s.proposal.levers);
    const line = (label: string, actual: number, target: number | null) =>
      label + ' ' + toman(actual) + (target === null ? '؛ هدف ثبت نشده است.' : ' از ' + toman(target) + ' (' + pct(actual * 100 / target) + '). ' +
        (actual >= target ? 'به هدف رسیدید.' : toman(target - actual) + ' تا هدف مانده است.'));
    const reply = [s.name, s.revenue.available ? line('درآمد فروش', s.revenue.actual, s.revenue.target) : 'درآمد فروش ' + toman(s.revenue.actual) + '؛ ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.',
      path && `سهم برنامه تا پایان امروز ${toman(path.scheduled)}؛ مانده تا این سهم ${toman(path.shortfall)}. از امروز تا پایان دوره روزانه ${toman(path.dailyFromToday)} فروش لازم است.`,
      scenarioAsked && (scenarios ? `با فرض توقف فروش امروز و تکرار میانگین هفته اخیر از فردا، فروش پایان دوره ${toman(scenarios.recent.end)} و کسری ${toman(scenarios.recent.gap)} می‌شود. با سرعت هفته پیش از آن، فروش ${toman(scenarios.preceding.end)} و کسری ${toman(scenarios.preceding.gap)} می‌شود. این مقایسه سناریویی است.` : 'برای مقایسه سرعت فروش، هدف فعال، دو هفته کامل دارای فروش در همین دوره و دست‌کم یک روز باقی‌مانده لازم است.'),
      next && (next.evidence + ' ' + next.reason),
      line('سود ثبت‌شده', s.profit_so_far, s.goal ? Number(s.goal.target) : null),
      s.revenue.covered !== null && s.revenue.covered < 100 ? 'بهای خرید مثبت برای همه اقلام در ' + pct(s.revenue.covered) + ' مبلغ فروش ثبت شده است.' : ''].filter(Boolean).join('\n');
    return { reply, speak: { text: speakable(reply), lang: 'fa-IR' }, mode: 'rules', tools: ['goal_progress'], actions: [...(next ? [{ label: next.label, href: next.href }] : []), { label: 'هدف درآمد و سود', href: '/goal?h=' + s.horizon }] };
  }
  if (periodDays(question) === null || comparisonWindows(question)?.includes(null)) {
    const reply = 'بازه را بین ۱ تا ۳۶۶ روز مشخص کن.';
    return { reply, speak: { text: reply, lang: 'fa-IR' }, mode: 'rules', tools: [], actions: [] };
  }
  const topic = guidanceTopic(question);
  if (topic && llmEnabled() && wantsGuidance(question) && !['app_guide', 'performance', 'product_sales', 'sales_report'].includes(ruleIntent(question))) {
    const result = await requestGuidance(topic, process.env, deadline);
    if (result.reply) return { reply: result.reply, speak: { text: result.reply, lang: 'fa-IR' }, mode: 'llm', tools: ['business_guidance'], actions: [] };
    if (ruleIntent(question) === 'general_advice') return answerByRules(run, question, asOf, result.reason);
    const reply = 'پیشنهاد عمومی: برای ' + topic + ' یک تغییر کوچک را آزمایش کن و نتیجه را با دوره مشابه مقایسه کن.';
    return {reply, speak: {text: reply, lang:'fa-IR'}, mode:'rules', tools:[], actions:[], fallback_reason:result.reason};
  }
  return answerByRules(run, question, asOf);
}
