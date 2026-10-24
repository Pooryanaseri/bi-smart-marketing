// scripts/deploy-check.mjs: the installer's settings checklist (pure part), in Persian, never echoing a secret.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { envChecks } from '../scripts/deploy-check.mjs';

const good = {
  APP_BASE_URL: 'https://app.example.ir', OPT_OUT_SECRET: 'x'.repeat(40), SMS_WEBHOOK_SECRET: 'y'.repeat(40),
  RUNTIME_DATABASE_URL: 'postgresql://app_runtime:p@db.example.ir:5432/app', JOBS_DATABASE_URL: 'postgresql://app_jobs:p@db.example.ir:5432/app',
  SUPABASE_URL: 'https://abc.supabase.co', SUPABASE_ANON_KEY: 'anon', MESSAGING_ENABLED: 'true', OWNER_NOTIFICATIONS_ENABLED: 'true',
  SMS_PROVIDER: 'kavenegar', KAVENEGAR_API_KEY: 'k',
};
const failed = (env, o) => envChecks(env, o).filter((c) => !c.ok && c.required).map((c) => c.text);

test('a complete production setup passes', () => {
  assert.deepEqual(failed(good), []);
});

test('each missing or unsafe setting is named, with what to do', () => {
  assert.ok(failed({ ...good, APP_BASE_URL: 'http://app.example.ir' }).some((t) => t.startsWith('APP_BASE_URL')), 'https only');
  assert.ok(failed({ ...good, OPT_OUT_SECRET: 'short' }).some((t) => t.startsWith('OPT_OUT_SECRET')));
  assert.ok(failed({ ...good, SMS_PROVIDER: 'sandbox' }).some((t) => t.startsWith('SMS_PROVIDER')), 'sending with the sandbox');
  assert.ok(failed({ ...good, KAVENEGAR_API_KEY: '' }).some((t) => t.startsWith('KAVENEGAR_API_KEY')));
  assert.ok(failed({ ...good, DEV_LOGIN_ENABLED: 'true' }).length === 1);
  for (const c of envChecks({})) assert.ok(c.ok || c.fix.length > 10, c.text);
  // only the web app's or the worker's settings
  assert.deepEqual(failed({ ...good, JOBS_DATABASE_URL: '' }, { web: true, worker: false }), []);
  assert.ok(failed({ ...good, RUNTIME_DATABASE_URL: '' }, { web: false, worker: true }).length === 0);
  const text = JSON.stringify(envChecks(good));
  assert.doesNotMatch(text, /xxxx|yyyy|app_runtime:p@/, 'no secret is printed');
});
