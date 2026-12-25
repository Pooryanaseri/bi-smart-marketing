#!/usr/bin/env node
// Morning job: one digest to each seller's owner when decisions wait for them (migration 0051), and with the
// morning brief (0136) every day: yesterday's sales and profit and today's calls (Saturdays also the week behind, 0152).
// Bale when the owner linked it, else SMS.
//
//   OWNER_NOTIFICATIONS_ENABLED=true node scripts/jobs/notify-owner.mjs [--day=YYYY-MM-DD]
//
// Switches: this global env flag (off unless exactly "true") and each seller's owner_notify_enabled.
// Idempotent: one digest per seller per day (claim_owner_digest); the provider gets the idempotency key.
// The text has counts and a link only - no customer data.
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { providerFromEnv } from '../lib/sms-providers.mjs';
import { baleEnabled, baleProvider } from '../../src/lib/bale.mjs';
import { whyWeek } from '../../src/lib/whyweek.mjs';
import { toman } from '../../src/lib/explain.mjs';
import { TOOLS } from '../../src/lib/goal.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c7';
const FA = (n) => String(n).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);
const LABELS = [['campaigns', 'کمپین'], ['suggestions', 'پیشنهاد'], ['bundles', 'باندل'], ['corrections', 'اصلاح خودکار'], ['referrals', 'معرفی'],
  ['held_back', 'کمپین ارسال‌نشده'], ['insights', 'تصمیم از تحلیل‌ها'], ['cheques_due', 'چک با سررسید نزدیک'], ['acc_problems', 'ثبت ناموفق در حسابداری']];
const ACCOUNTING = ['cheques_due', 'acc_problems'];

const money = (v) => toman(Math.round(Number(v) || 0));   // the app's one toman wording

/**
 * The digest text (pure, tested); with the morning brief (0136), yesterday's sales and today's calls come first, and on
 * Saturdays the week behind (0152): its net profit against a usual week and the biggest cause.
 */
/**
 * 0191: the recovery quota, when the running goal is under the internal line (goal + 10%): what each day must bring
 * from today against the average so far, and the two tools with the most profit (public.goal_recovery_brief).
 */
export function recoveryLine(r) {
  if (!r) return null;
  const tools = (r.tools ?? []).map((t) => `${(TOOLS[t.key]?.label ?? t.key).replace(/^\S+\s/, '')} (روزی حدود ${money(t.per_day)})`);
  return `سهمیه جبران امروز: برای هدف با حاشیه ${FA(r.margin_pct ?? 10)}٪ روزی ${money(r.needed_per_day)} سود لازم است (تا حالا روزی ${money(r.avg_per_day)}؛ ${FA(r.pct)}٪ برنامه).`
    + (tools.length ? ` کارهای پرسودتر: ${tools.join('، ')}.` : '');
}

export function digestText(summary, baseUrl, weekLine = null, viaBale = false, recovery = null) {
  const parts = LABELS.filter(([k]) => Number(summary[k]) > 0).map(([k, fa]) => `${FA(summary[k])} ${fa}`);
  const total = LABELS.reduce((a, [k]) => a + Number(summary[k] ?? 0), 0);
  const base = String(baseUrl).replace(/\/$/, '');
  const books = ACCOUNTING.some((k) => Number(summary[k]) > 0) ? `\nحسابداری: ${base}/accounting?tab=${Number(summary.cheques_due) > 0 ? 'cheques' : 'reports'}` : '';
  const b = summary.brief;
  const brief = b ? [
    'صبح بخیر!',
    Number(b.orders) > 0 ? `دیروز ${FA(b.orders)} فاکتور، ${money(b.revenue)} فروش و ${money(b.net_profit)} سود خالص.` : 'دیروز فروشی ثبت نشد.',
    ...(Number(b.calls) > 0 ? [`امروز ${FA(b.calls)} مشتری همیشگی برای تماس منتظرند.`] : []),
    ...(weekLine ? [weekLine] : []),
    ...(recovery ? [recovery] : []),
  ].join('\n') : (recovery ?? '');
  // 0175+: in Bale, campaigns and bundles can be decided from the chat the owner records sales in
  const decidable = Number(summary.campaigns ?? 0) + Number(summary.bundles ?? 0);
  const decisions = total > 0 ? `${FA(total)} مورد منتظر تصمیم شماست: ${parts.join('، ')}.${viaBale && decidable > 0
    ? '\nکمپین‌ها و بسته‌ها را از گفت‌وگوی ثبت فروش در بله هم می‌شود تأیید کرد: «تصمیم‌ها» را بفرستید.' : ''}` : '';
  return [brief, decisions].filter(Boolean).join('\n') + `\nبررسی: ${base}/${b ? '' : 'today'}${books}`;
}

export async function runSeller(client, sellerId, day, { provider, baseUrl, bale = null }) {
  const inTx = async (fn) => {
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
      const r = await fn();
      await client.query('COMMIT');
      return r;
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  };
  const claim = await inTx(async () => (await client.query('SELECT * FROM public.claim_owner_digest($1::date)', [day])).rows[0]);
  if (!claim) return { sent: false };
  // Saturday (the Persian week's first day): the week that ended yesterday, in one line
  const isSaturday = new Date(`${day}T12:00:00Z`).getUTCDay() === 6;
  let weekLine = null;
  if (isSaturday && claim.summary?.brief) {
    const d = await inTx(async () => (await client.query("SELECT public.week_drivers($1::date - 1) AS d", [day])).rows[0].d);
    weekLine = whyWeek(d).line;
  }
  // 0191: the recovery quota when the goal is under its internal line (never blocks the digest)
  const recovery = recoveryLine(await inTx(async () => (await client.query('SELECT public.goal_recovery_brief($1::date) AS r', [day])).rows[0].r).catch(() => null));
  // No extra send or recipient. Only attach the link to a requested daily brief.
  const due = claim.summary?.brief && await inTx(async () =>
    (await client.query('SELECT public.job_growth_due() AS due')).rows[0].due
  ).catch(() => false);
  const reminder = due ? '\nمرور رشد آماده است. ' + baseUrl + '/growth' : '';
  const text = digestText(claim.summary, baseUrl, weekLine, false, recovery) + reminder;
  const baleText = digestText(claim.summary, baseUrl, weekLine, true, recovery) + reminder;
  // 0136: the owner's Bale chat first when linked (and Bale is on); SMS if Bale fails or there is no chat
  let r = { ok: false, error: 'no channel' }, used = provider;
  if (claim.bale_chat_id && bale) { r = await bale.send({ chatId: claim.bale_chat_id, text: baleText }); used = bale; }
  if (!r.ok && claim.phone) { r = await provider.send({ to: claim.phone, text, idempotencyKey: `${sellerId}:${claim.idempotency_key}` }); used = provider; }
  await inTx(() => client.query('SELECT public.record_owner_notification($1, $2, $3, $4, $5, $6)',
    [claim.notification_id, text, r.ok, used.name, r.providerMessageId ?? null, r.error ?? null]));
  return { sent: r.ok, error: r.error };
}

async function main() {
  if (process.env.OWNER_NOTIFICATIONS_ENABLED !== 'true') {
    console.log('owner notifications: global switch is off (OWNER_NOTIFICATIONS_ENABLED != "true"); nothing sent');
    return;
  }
  const day = process.argv.find((a) => a.startsWith('--day='))?.split('=')[1]
    ?? new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) throw new Error(`invalid day: ${day}`);
  const baseUrl = process.env.APP_BASE_URL;
  if (!baseUrl) throw new Error('APP_BASE_URL is required (the link in the SMS)');
  const provider = providerFromEnv(process.env, { purpose: 'service' });
  const bale = baleEnabled() ? baleProvider({ token: process.env.BALE_BOT_TOKEN }) : null;
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    await forEachSeller(client, async (c, s) => {
      try {
        const r = await runSeller(c, s.id, day, { provider, baseUrl, bale });
        console.log(`✓ ${s.name}: ${r.sent ? 'digest sent' : r.error ? `failed (${r.error})` : 'nothing to send'}`);
        if (r.error) failed++;
      } catch (e) { failed++; console.error(`✗ ${s.name}: ${e.message}`); }
    });
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ notify-owner.mjs: ${e.message}`); process.exit(1); });
}
