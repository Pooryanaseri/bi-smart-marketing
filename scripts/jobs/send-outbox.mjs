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
import { optOutKeyword, sentText } from '../../src/lib/sms.mjs';
import { baleEnabled, baleProvider } from '../../src/lib/bale.mjs';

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
 *           baseUrl: string, secret: string, sellerIds?: string[], limit?: number, bale?: { name: string, send: Function } | null }} o
 *   bale (0101): when given, a message to a customer linked on Bale (store prefers Bale) goes there first; SMS if it fails.
 */
export async function runOutbox({ client, provider, now = new Date().toISOString(), baseUrl, secret, sellerIds, limit = 100, bale = null }) {
  const ids = sellerIds ?? (await activeSellers(client)).map((r) => r.id);
  const summary = {};
  for (const sellerId of ids) {
    const counts = { claimed: 0, sent: 0, retry: 0, failed: 0, skipped: 0, errors: 0 };
    let batch;
    try {
      // profit gates price an SMS by its parts; the real opt-out link length is known only here (0058), and the
      // store's short link adds its own (0095)
      const withLink = await asTenant(client, sellerId, async () =>
        (await client.query('SELECT public.store_click_url() IS NOT NULL AS l')).rows[0].l);
      await asTenant(client, sellerId, () => client.query('SELECT public.note_sms_footer($1)', [sentText('', baseUrl, withLink).length]));
      batch = await asTenant(client, sellerId, async () => {
        await client.query("SELECT set_config('app.hub_origin',$1,true)", [String(baseUrl ?? '').replace(/\/$/, '')]);
        return (await client.query('SELECT * FROM public.claim_outbox_batch($1, $2::timestamptz)', [limit, now])).rows;
      });
      // each message's own short link code, when the store set a destination (0095)
      const codes = batch.length ? await asTenant(client, sellerId, async () => (await client.query(
        'SELECT log_id, link_code, click_url FROM public.message_link_codes($1::uuid[])', [batch.map((m) => m.log_id)])).rows) : [];
      const codeOf = new Map(codes.filter((c) => c.click_url).map((c) => [c.log_id, c.link_code]));
      for (const m of batch) m.link_code = codeOf.get(m.log_id) ?? null;
      // the customers linked on Bale, when the store prefers it (0101)
      if (bale && batch.length) {
        const chats = await asTenant(client, sellerId, async () => (await client.query(
          'SELECT log_id, chat_id FROM public.message_bale_targets($1::uuid[])', [batch.map((m) => m.log_id)])).rows);
        const chatOf = new Map(chats.map((c) => [c.log_id, c.chat_id]));
        for (const m of batch) m.bale_chat = chatOf.get(m.log_id) ?? null;
      }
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
        let result, via = provider.name;
        if (m.channel !== 'sms' || (!m.phone && !m.bale_chat)) {
          result = { ok: false, error: `unsupported channel or missing address (${m.channel})` };
        } else {
          const text = renderMessage(m.message, { baseUrl, logId: m.log_id, secret, linkCode: m.link_code, optOutKeyword: optOutKeyword() });
          if (m.bale_chat) {
            result = await bale.send({ chatId: m.bale_chat, text });
            if (result.ok) { via = bale.name; counts.bale = (counts.bale ?? 0) + 1; }
          }
          if (!result?.ok && m.phone) result = await provider.send({ to: m.phone, text, idempotencyKey: m.idempotency_key });
        }
        const state = await asTenant(client, sellerId, async () =>
          (await client.query('SELECT public.report_send_result($1, $2, $3, $4, $5, $6::timestamptz) AS s',
            [m.log_id, result.ok, via, result.providerMessageId ?? null, result.error ?? null, now])).rows[0].s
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
    // post-purchase questions (0100): same provider, kill switch, quiet hours and daily cap; one short link
    try {
      const asks = await asTenant(client, sellerId, async () =>
        (await client.query('SELECT * FROM public.claim_feedback_batch($1, $2::timestamptz)', [limit, now])).rows);
      for (const f of asks) {
        try {
          const text = `${f.message}\nنظر یا لغو پیام: ${baseUrl.replace(/\/$/, '')}/f/${f.code}`;
          const result = f.phone ? await provider.send({ to: f.phone, text, idempotencyKey: f.idempotency_key })
            : { ok: false, error: 'missing phone' };
          const state = await asTenant(client, sellerId, async () => (await client.query(
            'SELECT public.report_feedback_send($1, $2, $3, $4, $5, $6::timestamptz) AS s',
            [f.request_id, result.ok, provider.name, result.providerMessageId ?? null, result.error ?? null, now])).rows[0].s);
          counts.feedback = (counts.feedback ?? 0) + (state === 'sent' ? 1 : 0);
        } catch (e) {
          counts.errors++;
          console.error(`✗ ${sellerId}: question ${f.request_id} not reported (${e.message}); lease will expire and retry`);
        }
      }
    } catch (e) {
      counts.errors++;
      console.error(`✗ ${sellerId}: feedback claim failed (${e.message})`);
    }
    // digital receipts (0130): queued from the last day's purchases, then sent like the questions; one short link
    try {
      await asTenant(client, sellerId, () => client.query('SELECT public.queue_receipts($1::timestamptz)', [now]));
      const receipts = await asTenant(client, sellerId, async () =>
        (await client.query('SELECT * FROM public.claim_receipt_batch($1, $2::timestamptz)', [limit, now])).rows);
      for (const f of receipts) {
        try {
          const text = `${f.message}\n${baseUrl.replace(/\/$/, '')}/i/${f.code}`;
          const result = f.phone ? await provider.send({ to: f.phone, text, idempotencyKey: f.idempotency_key })
            : { ok: false, error: 'missing phone' };
          const state = await asTenant(client, sellerId, async () => (await client.query(
            'SELECT public.report_receipt_send($1, $2, $3, $4, $5, $6::timestamptz) AS s',
            [f.request_id, result.ok, provider.name, result.providerMessageId ?? null, result.error ?? null, now])).rows[0].s);
          counts.receipts = (counts.receipts ?? 0) + (state === 'sent' ? 1 : 0);
        } catch (e) {
          counts.errors++;
          console.error(`✗ ${sellerId}: receipt ${f.request_id} not reported (${e.message}); lease will expire and retry`);
        }
      }
    } catch (e) {
      counts.errors++;
      console.error(`✗ ${sellerId}: receipts failed (${e.message})`);
    }
    try {
      const letters = await asTenant(client, sellerId, async () =>
        (await client.query('SELECT * FROM public.claim_birthday_letters($1,$2)', [now, limit])).rows);
      for (const letter of letters) {
        const message = letter.season === 0
          ? `${letter.store}: برای دریافت هدیه تولد، روز و ماه تولدتان را ثبت کنید.`
          : `${letter.store}: تولدتان مبارک! هدیه تولدتان را انتخاب کنید.`;
        const url = new URL('/birthday/' + letter.token, baseUrl);
        const result = await provider.send({ to: letter.phone, text: message + '\nانتخاب یا لغو پیامک: ' + url.href, idempotencyKey: 'birthday-letter:' + letter.token });
        await asTenant(client, sellerId, () => client.query('SELECT public.finish_birthday_letter($1,$2,$3)', [letter.token, letter.attempt, result.ok]));
        if (result.ok) counts.sent++;
        else counts.retry++;
      }
    } catch (e) {
      counts.errors++;
      console.error(`✗ ${sellerId}: birthday delivery failed (${e.message})`);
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
  // the real opt-out link length is recorded per seller before each batch (note_sms_footer, 0058)
  const nowArg = process.argv.find((a) => a.startsWith('--now='))?.slice('--now='.length);
  const provider = providerFromEnv();
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  try {
    const bale = baleEnabled() ? baleProvider({ token: process.env.BALE_BOT_TOKEN }) : null;
    const summary = await runOutbox({ client, provider, now: nowArg, baseUrl, secret, bale });
    for (const [seller, c] of Object.entries(summary)) {
      console.log(`${seller}: claimed ${c.claimed}, sent ${c.sent}, retry ${c.retry}, failed ${c.failed}, skipped ${c.skipped}, questions ${c.feedback ?? 0}, receipts ${c.receipts ?? 0}, by Bale ${c.bale ?? 0}, errors ${c.errors} (${provider.name})`);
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
