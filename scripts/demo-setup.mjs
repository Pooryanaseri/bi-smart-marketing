#!/usr/bin/env node
// «نسخه نمایشی» in one command, on any computer (Windows too):
//
//   npm run demo:setup -- "postgresql://postgres.<project>:<password>@<host>:5432/postgres"
//
// (or DATABASE_URL in the environment). With the database's admin connection it
//   1. applies the database structure (every pending migration, as `npm run migrate`),
//   2. makes the sample stores and runs the nightly analyses once for their data date,
//   3. gives the app's own login (app_runtime) a fresh random password, then CONNECTS with it to prove it works,
//   4. prints the exact RUNTIME_DATABASE_URL to paste into the hosting panel, and the other variables the demo needs.
// The password is never typed by hand in two places, so they cannot differ. Safe to run again (a new password each
// time: paste the new string). The connection strings are printed only on this computer and saved to
// demo-vercel-env.txt here (git-ignored), nowhere else.
import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import pg from 'pg';
import { SEED_ANCHOR } from './seed.mjs';
import { dbErrorKind } from '../src/lib/db-errors.mjs';

const ADVICE = {
  password: 'رمز این رشته اتصال درست نیست. در Supabase → Connect رشته را دوباره کپی کنید و به‌جای [YOUR-PASSWORD] رمز دیتابیس را بگذارید (Reset database password اگر یادتان نیست؛ فقط حروف و عدد).',
  pooler_user: 'نام کاربر در رشته باید postgres.<شناسه پروژه> باشد (همان که Supabase → Connect → Session pooler نشان می‌دهد).',
  url: 'رشته اتصال درست نیست. اگر رمز نویسه‌هایی مثل @ # / ? % دارد، با Reset database password رمزی فقط از حروف و عدد بگیرید.',
  host: 'میزبان پیدا نشد. رشته Session pooler را از Supabase → Connect کپی کنید (رشته Direct در بیشتر شبکه‌ها کار نمی‌کند).',
  unreachable: 'دیتابیس جواب نداد. رشته Session pooler (درگاه 5432) را به‌کار ببرید و ببینید پروژه Supabase متوقف (Paused) نباشد.',
  ssl: 'اتصال امن برقرار نشد. اگر در رشته ?sslmode=… هست، آن را بردارید.',
};
const fail = (step, e) => {
  const kind = dbErrorKind(e);
  console.error(`\n❌ demo:setup — ${step}\n   ${ADVICE[kind] ?? e.message}`);
  process.exit(1);
};

const url = process.argv.slice(2).find((a) => /^postgres(ql)?:\/\//.test(a)) ?? process.env.DATABASE_URL?.trim();
if (!url) {
  console.error('❌ رشته اتصال دیتابیس را بدهید:\n   npm run demo:setup -- "postgresql://postgres.<شناسه پروژه>:<رمز>@<میزبان>:5432/postgres"\n   (از Supabase → Connect → Session pooler)');
  process.exit(2);
}

// 0. the connection works at all
{
  const c = new pg.Client({ connectionString: url });
  try { await c.connect(); await c.query('SELECT 1'); } catch (e) { fail('اتصال به دیتابیس', e); } finally { await c.end().catch(() => {}); }
  console.log('✓ اتصال به دیتابیس');
}

// 1-2. structure, sample stores, analyses (the existing scripts, with this connection)
const env = { ...process.env, DATABASE_URL: url, JOBS_DATABASE_URL: url, NODE_ENV: 'development' };
const steps = [
  ['ساختار دیتابیس', ['scripts/migrate.mjs', 'up']],
  ['فروشگاه نمونه', ['scripts/seed.mjs', '--allow-nonlocal']],
  ['تحلیل مشتری‌ها', ['scripts/jobs/refresh-analytics.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['سبد خرید', ['scripts/jobs/refresh-affinity.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['پیشنهادها', ['scripts/jobs/generate-suggestions.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['از داده تا ارزش', ['scripts/jobs/refresh-insights.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['مدل‌ها', ['scripts/jobs/train-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['امتیاز مدل‌ها', ['scripts/jobs/score-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['پیش‌بینی فروش', ['scripts/jobs/forecast-sales.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['گزارش‌ها', ['scripts/jobs/refresh-reports.mjs', `--as-of=${SEED_ANCHOR}`]],
];
for (const [name, args] of steps) {
  process.stdout.write(`… ${name}`);
  const r = spawnSync(process.execPath, args, { env, encoding: 'utf8' });
  if (r.status !== 0) {
    console.error(`\n❌ demo:setup — ${name}\n${(r.stderr || r.stdout || '').trim().split('\n').slice(-6).join('\n')}`);
    process.exit(r.status ?? 1);
  }
  console.log(`\r✓ ${name}   `);
}

// 3. the app's login: a fresh password, set and then proven by connecting with it
const password = randomBytes(24).toString('base64').replace(/[^A-Za-z0-9]/g, '').slice(0, 28) + randomBytes(2).toString('hex');
const admin = new pg.Client({ connectionString: url });
await admin.connect();
try {
  await admin.query(`ALTER ROLE app_runtime WITH LOGIN PASSWORD ${admin.escapeLiteral(password)}`);
} catch (e) { fail('رمز کاربر اپ (app_runtime)', e); } finally { await admin.end().catch(() => {}); }

const runtime = new URL(url);
// Supabase's pooler names the role «<role>.<project>»; a direct or other connection names it plainly
runtime.username = runtime.username.includes('.') ? `app_runtime.${runtime.username.split('.').slice(1).join('.')}` : 'app_runtime';
runtime.password = password;
const runtimeUrl = runtime.toString();
let proven = null;
for (let i = 0; i < 6 && !proven; i++) {
  const c = new pg.Client({ connectionString: runtimeUrl });
  try {
    await c.connect();
    proven = (await c.query('SELECT current_user AS u')).rows[0].u;
  } catch (e) {
    if (i === 5) fail('اتصال آزمایشی با کاربر اپ', e);
    await new Promise((r) => setTimeout(r, 3000));          // the pooler may take a moment to see the new password
  } finally { await c.end().catch(() => {}); }
}
console.log(`✓ اتصال اپ آزمایش شد (${proven})`);

// 4. what to paste
const lines = [
  `RUNTIME_DATABASE_URL=${runtimeUrl}`,
  'DEMO_LOGIN=open',
  `ANALYTICS_AS_OF=${SEED_ANCHOR}`,
];
writeFileSync('demo-vercel-env.txt', `${lines.join('\n')}\n`);
console.log(`
==============================================================
در Vercel → Settings → Environment Variables این‌ها را بگذارید
(مقدار قبلی RUNTIME_DATABASE_URL را کامل پاک و این را جایگزین کنید)،
بعد Deployments → Redeploy:

${lines.join('\n')}

(همین‌ها در فایل demo-vercel-env.txt هم ذخیره شد.)
JWT_SECRET یا SESSION_SECRET (۳۲+ نویسه) هم باید در Vercel باشد.
==============================================================`);
