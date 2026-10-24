#!/usr/bin/env node
// Morning job: one SMS digest to each seller's owner when decisions wait for them (migration 0051).
//
//   OWNER_NOTIFICATIONS_ENABLED=true node scripts/jobs/notify-owner.mjs [--day=YYYY-MM-DD]
//
// Switches: this global env flag (off unless exactly "true") and each seller's owner_notify_enabled.
// Idempotent: one digest per seller per day (claim_owner_digest); the provider gets the idempotency key.
// The text has counts and a link only - no customer data.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { providerFromEnv } from '../lib/sms-providers.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c7';
const FA = (n) => String(n).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);
const LABELS = [['campaigns', 'کمپین'], ['suggestions', 'پیشنهاد'], ['bundles', 'باندل'], ['corrections', 'اصلاح خودکار'], ['referrals', 'معرفی'],
  ['held_back', 'کمپین ارسال‌نشده'], ['insights', 'تصمیم از تحلیل‌ها'], ['cheques_due', 'چک با سررسید نزدیک'], ['acc_problems', 'ثبت ناموفق در حسابداری']];
const ACCOUNTING = ['cheques_due', 'acc_problems'];

/** The digest text (pure, tested). */
export function digestText(summary, baseUrl) {
  const parts = LABELS.filter(([k]) => Number(summary[k]) > 0).map(([k, fa]) => `${FA(summary[k])} ${fa}`);
  const total = LABELS.reduce((a, [k]) => a + Number(summary[k] ?? 0), 0);
  const base = String(baseUrl).replace(/\/$/, '');
  const books = ACCOUNTING.some((k) => Number(summary[k]) > 0) ? `\nحسابداری: ${base}/accounting?tab=${Number(summary.cheques_due) > 0 ? 'cheques' : 'reports'}` : '';
  return `${FA(total)} مورد منتظر تصمیم شماست: ${parts.join('، ')}.\nبررسی: ${base}/today${books}`;
}

export async function runSeller(client, sellerId, day, { provider, baseUrl }) {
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
  const text = digestText(claim.summary, baseUrl);
  const r = await provider.send({ to: claim.phone, text, idempotencyKey: `${sellerId}:${claim.idempotency_key}` });
  await inTx(() => client.query('SELECT public.record_owner_notification($1, $2, $3, $4, $5, $6)',
    [claim.notification_id, text, r.ok, provider.name, r.providerMessageId ?? null, r.error ?? null]));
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
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id, day, { provider, baseUrl });
        console.log(`✓ ${s.name}: ${r.sent ? 'digest sent' : r.error ? `failed (${r.error})` : 'nothing to send'}`);
        if (r.error) failed++;
      } catch (e) { failed++; console.error(`✗ ${s.name}: ${e.message}`); }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ notify-owner.mjs: ${e.message}`); process.exit(1); });
}
