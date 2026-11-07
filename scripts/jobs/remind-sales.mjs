#!/usr/bin/env node
// Evening job (migration 0163): a reminder on Bale to each member who linked their chat for recording sales, on a day
// their store recorded no valid sale. Once per member per day (claim_sale_reminders marks it before sending).
//
//   node scripts/jobs/remind-sales.mjs [--day=YYYY-MM-DD]
//
// Switches: BALE_ENABLED (the bot, global) and each store's sale_reminder_enabled. The text has the store's name
// only: no customer data, no figures.
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { baleEnabled, baleProvider } from '../../src/lib/bale.mjs';
import { reminderText } from '../../src/lib/bale-sale.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c8';

export async function runSeller(client, sellerId, day, bale) {
  await client.query('BEGIN');
  let rows;
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    rows = (await client.query('SELECT * FROM public.claim_sale_reminders($1::date)', [day])).rows;
    await client.query('COMMIT');
  } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  let sent = 0, failed = 0;
  for (const r of rows) {
    const res = await bale.send({ chatId: r.chat_id, text: reminderText(r.store) });
    if (res.ok) sent++; else failed++;
  }
  return { sent, failed };
}

async function main() {
  if (!baleEnabled()) { console.log('sale reminders: Bale is off (BALE_ENABLED != "true" or no token); nothing sent'); return; }
  const day = process.argv.find((a) => a.startsWith('--day='))?.split('=')[1]
    ?? new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) throw new Error(`invalid day: ${day}`);
  const bale = baleProvider({ token: process.env.BALE_BOT_TOKEN });
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    await forEachSeller(client, async (c, s) => {
      try {
        const r = await runSeller(c, s.id, day, bale);
        console.log(`✓ ${s.name}: ${r.sent} reminders sent${r.failed ? `, ${r.failed} failed` : ''}`);
        failed += r.failed;
      } catch (e) { failed++; console.error(`✗ ${s.name}: ${e.message}`); }
    });
  } finally { await client.end(); }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ remind-sales.mjs: ${e.message}`); process.exit(1); });
}
