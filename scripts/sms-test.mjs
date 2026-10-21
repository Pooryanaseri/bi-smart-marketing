#!/usr/bin/env node
// Checks the configured SMS provider with ONE test message to the operator's own phone.
//
//   npm run sms:test -- --to=09xxxxxxxxx            (dry run: shows provider and text only)
//   npm run sms:test -- --to=09xxxxxxxxx --confirm  (really sends)
//
// No customer data and no marketing text; it does not touch the database. The
// real sending jobs still need MESSAGING_ENABLED=true and each seller's switch.
import { providerFromEnv } from './lib/sms-providers.mjs';
import { normalizeMobile } from './lib/shop-mapping.mjs';

const arg = (k) => process.argv.find((a) => a.startsWith(`--${k}=`))?.split('=')[1];
const to = normalizeMobile(arg('to'));
if (!to) { console.error('usage: npm run sms:test -- --to=09xxxxxxxxx [--confirm]'); process.exit(2); }
const provider = providerFromEnv();
const text = 'پیام آزمایشی اتصال پنل پیامک — نیازی به پاسخ نیست.';
console.log(`provider: ${provider.name}, to: ${to.slice(0, 4)}***${to.slice(-3)}`);
if (!process.argv.includes('--confirm')) { console.log('dry run: nothing sent (add --confirm to send one message)'); process.exit(0); }
const r = await provider.send({ to, text, idempotencyKey: `sms-test:${Date.now()}` });
console.log(r.ok ? `✓ accepted by provider, id ${r.providerMessageId}` : `✗ ${r.error}`);
process.exit(r.ok ? 0 : 1);
