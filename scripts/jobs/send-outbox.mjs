#!/usr/bin/env node
// Outbox worker: sends queued campaign messages through the configured provider.
//
//   MESSAGING_ENABLED=true node scripts/jobs/send-outbox.mjs [--now=ISO]
//
// Two kill switches must both be on (CLAUDE.md §9):
//   1. global  : env MESSAGING_ENABLED=true (anything else = nothing is sent)
//   2. seller  : messaging_settings.messaging_enabled (checked in SQL per claim)
// Tenant safety (GR-03): per seller, as role app_worker with that seller's claims;
// the outbox functions are not callable by end users at all (review C-01).
// Idempotency (GR-04): claims use a lease; reports on a non-'sending' row are
// no-ops; the provider gets the log's idempotency key.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { providerFromEnv } from '../lib/sms-providers.mjs';
import { renderMessage } from '../../src/lib/opt-out-token.mjs';
import { sentText } from '../../src/lib/sms.mjs';

const JOB_SUB = '00000000-0000-0000-0000-0000000005e0';

async function asTenant(client, sellerId, fn) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const r = await fn();
    await client.query('COMMIT');
    return r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

/**
 * Send every due message once. Returns per-seller counts.
 * @param {{ client: import('pg').Client, provider: { name: string, send: Function }, now?: string,
 *           baseUrl: string, secret: string, sellerIds?: string[], limit?: number }} o
 */
export async function runOutbox({ client, provider, now = new Date().toISOString(), baseUrl, secret, sellerIds, limit = 100 }) {
  const ids = sellerIds ?? (await activeSellers(client)).map((r) => r.id);
  const summary = {};
  for (const sellerId of ids) {
    const counts = { claimed: 0, sent: 0, retry: 0, failed: 0, skipped: 0, errors: 0 };
    let batch;
    try {
      batch = await asTenant(client, sellerId, async () =>
        (await client.query('SELECT * FROM public.claim_outbox_batch($1, $2::timestamptz)', [limit, now])).rows
      );
    } catch (e) {
      counts.errors++;
      console.error(`✗ ${sellerId}: claim failed (${e.message}); other sellers continue`);
      summary[sellerId] = counts;
      continue;
    }
    counts.claimed = batch.length;
    for (const m of batch) {
      // One bad message must not stop the batch or the other sellers; an
      // unreported claim simply expires and is retried (or dead-lettered).
      try {
        let result;
        if (m.channel !== 'sms' || !m.phone) {
          result = { ok: false, error: `unsupported channel or missing address (${m.channel})` };
        } else {
          const text = renderMessage(m.message, { baseUrl, logId: m.log_id, secret });
          result = await provider.send({ to: m.phone, text, idempotencyKey: m.idempotency_key });
        }
        const state = await asTenant(client, sellerId, async () =>
          (await client.query('SELECT public.report_send_result($1, $2, $3, $4, $5, $6::timestamptz) AS s',
            [m.log_id, result.ok, provider.name, result.providerMessageId ?? null, result.error ?? null, now])).rows[0].s
        );
        if (state === 'sent') counts.sent++;
        else if (state === 'queued') counts.retry++;
        else if (state === 'failed') counts.failed++;
        else counts.skipped++;
      } catch (e) {
        counts.errors++;
        console.error(`✗ ${sellerId}: message ${m.log_id} not reported (${e.message}); lease will expire and retry`);
      }
    }
    summary[sellerId] = counts;
  }
  return summary;
}

async function main() {
  if (process.env.MESSAGING_ENABLED !== 'true') {
    console.log('⏸ global kill switch: MESSAGING_ENABLED is not "true" — nothing sent.');
    return;
  }
  const secret = process.env.OPT_OUT_SECRET;
  const baseUrl = process.env.APP_BASE_URL;
  if (!secret || !baseUrl) throw new Error('OPT_OUT_SECRET and APP_BASE_URL are required (every message carries an opt-out link)');
  // profit gates price an SMS by its parts with an opt-out link of messaging_settings.sms_footer_chars (default 96, 0057)
  const footer = sentText('', baseUrl).length;
  if (footer > 96) console.warn(`⚠ the opt-out link adds ${footer} characters; set messaging_settings.sms_footer_chars to at least ${footer} so profit gates price every SMS part`);
  const nowArg = process.argv.find((a) => a.startsWith('--now='))?.slice('--now='.length);
  const provider = providerFromEnv();
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  try {
    const summary = await runOutbox({ client, provider, now: nowArg, baseUrl, secret });
    for (const [seller, c] of Object.entries(summary)) {
      console.log(`${seller}: claimed ${c.claimed}, sent ${c.sent}, retry ${c.retry}, failed ${c.failed}, skipped ${c.skipped}, errors ${c.errors} (${provider.name})`);
    }
  } finally {
    await client.end();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ send-outbox: ${e.message}`);
    process.exit(1);
  });
}
