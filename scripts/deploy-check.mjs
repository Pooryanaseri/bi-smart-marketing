#!/usr/bin/env node
// Preflight for whoever installs the platform (docs/deploy.md): is every setting there, does the database answer
// with the right logins, are all migrations applied, can the SMS panel be read? Each line says what to do, in Persian.
//
//   npm run deploy:check                 # everything that can be checked from here
//   npm run deploy:check -- --web        # only the web app's settings (Vercel)
//   npm run deploy:check -- --worker     # only the worker's settings
//
// Reads the environment only; prints no secret (lengths and yes/no). Exit 1 when anything required is missing.
import { readdirSync } from 'node:fs';
import pg from 'pg';
import { isMain } from './lib/is-main.mjs';
import { providerFromEnv } from './lib/sms-providers.mjs';

const has = (v) => typeof v === 'string' && v.trim() !== '';
const isUrl = (v, protocols) => { try { return protocols.includes(new URL(v).protocol); } catch { return false; } };

/**
 * The settings checks (pure, tested): [{ ok, required, text, fix }] for the web app and/or the worker.
 */
export function envChecks(env, { web = true, worker = true } = {}) {
  const out = [];
  const add = (ok, text, fix, required = true) => out.push({ ok: !!ok, required, text, fix });
  const sending = env.MESSAGING_ENABLED === 'true' || env.OWNER_NOTIFICATIONS_ENABLED === 'true';
  const secret = (k, why) => add(has(env[k]) && env[k].length >= 32, `${k} (${why})`, `یک رشته تصادفی دست‌کم ۳۲ نویسه بسازید: node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"`);

  add(env.APP_BASE_URL && isUrl(env.APP_BASE_URL, ['https:']), 'APP_BASE_URL با https (پیوند پیامک‌ها و لغو اشتراک)',
    'آدرس عمومی اپ را بگذارید، مثلاً https://app.example.ir');
  secret('OPT_OUT_SECRET', 'امضای پیوند لغو اشتراک؛ در وب و worker یکسان');
  if (web) {
    add(isUrl(env.RUNTIME_DATABASE_URL, ['postgres:', 'postgresql:']), 'RUNTIME_DATABASE_URL (ورود app_runtime برای اپ)',
      'از پنل پایگاه داده رشته اتصال بگیرید و نام کاربر را app_runtime بگذارید (رمز: npm run db:login-roles)');
    if (env.AUTH_PROVIDER === 'local') {
      // the local email login (0115): our own codes and sessions, the email through the host's SMTP
      secret('JWT_SECRET', 'امضای نشست‌های ورود ایمیلی');
      // the code goes by SMS to a mobile number and by email to an email (0120): at least one way must work
      const sms = has(env.SMS_PROVIDER) && env.SMS_PROVIDER !== 'sandbox';
      const mail = isUrl(env.SMTP_URL, ['smtps:', 'smtp:']) && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(env.MAIL_FROM ?? '');
      add(sms || mail, 'راهی برای فرستادن کد ورود (پنل پیامک یا SMTP)', 'SMS_PROVIDER واقعی (کاوه‌نگار یا http)، و/یا SMTP_URL و MAIL_FROM');
      add(sms, 'کد ورود با پیامک (ورود با شماره همراه)', 'SMS_PROVIDER و کلید پنل را در وب هم بگذارید؛ ترجیحاً خط خدماتی SMS_SERVICE_SENDER', false);
      add(mail, 'کد ورود با ایمیل (ورود با ایمیل)', 'SMTP_URL (smtps://USER:PASS@mail.example.ir:465) و MAIL_FROM', false);
    } else {
      add(isUrl(env.SUPABASE_URL, ['https:']) && has(env.SUPABASE_ANON_KEY), 'SUPABASE_URL و SUPABASE_ANON_KEY (ورود با کد ایمیلی)',
        'Supabase → Project Settings → API؛ یا روی میزبان ایرانی AUTH_PROVIDER=local (docs/deploy.md راه ج)');
    }
    if (sending) secret('SMS_WEBHOOK_SECRET', 'گزارش تحویل پیامک');
    add(env.DEV_LOGIN_ENABLED !== 'true', 'ورود آزمایشی خاموش', 'DEV_LOGIN_ENABLED را false بگذارید یا حذف کنید');
    if (env.SIGNUP_ENABLED === 'true') {
      // signup (0116): a store anyone can create must come with terms, a contact and a way to pay
      add(env.AUTH_PROVIDER === 'local', 'ثبت‌نام آزاد فقط با ورود ایمیلی خود اپ', 'AUTH_PROVIDER=local بگذارید یا SIGNUP_ENABLED را خاموش کنید');
      add(has(env.LEGAL_OPERATOR_NAME) && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(env.LEGAL_CONTACT_EMAIL ?? ''), 'نام و ایمیل ارائه‌دهنده در شرایط استفاده و حریم خصوصی',
        'LEGAL_OPERATOR_NAME و LEGAL_CONTACT_EMAIL را بگذارید');
      add(env.BILLING_GATEWAY === 'zarinpal' && /^[0-9a-f-]{36}$/i.test(env.ZARINPAL_MERCHANT_ID ?? ''), 'درگاه پرداخت اشتراک (زرین‌پال)',
        'BILLING_GATEWAY=zarinpal و ZARINPAL_MERCHANT_ID (۳۶ نویسه، از پنل زرین‌پال)', false);
    }
  }
  if (worker) {
    add(isUrl(env.JOBS_DATABASE_URL, ['postgres:', 'postgresql:']), 'JOBS_DATABASE_URL (ورود app_jobs برای worker)',
      'همان رشته اتصال با نام کاربر app_jobs');
    if (sending) {
      add(has(env.SMS_PROVIDER) && env.SMS_PROVIDER !== 'sandbox', 'SMS_PROVIDER واقعی (ارسال پیام روشن است)', 'kavenegar یا http بگذارید (docs/integrations.md)');
      if (env.SMS_PROVIDER === 'kavenegar') add(has(env.KAVENEGAR_API_KEY), 'KAVENEGAR_API_KEY', 'کاوه‌نگار → تنظیمات حساب → API Key');
      if (env.SMS_PROVIDER === 'http') add(isUrl(env.SMS_HTTP_URL, ['https:']) && has(env.SMS_HTTP_BODY_TEMPLATE) && has(env.SMS_HTTP_ID_PATH), 'تنظیمات پنل http',
        'SMS_HTTP_URL، SMS_HTTP_BODY_TEMPLATE و SMS_HTTP_ID_PATH را از مستندات پنل پر کنید');
      add(env.SMS_PROVIDER !== 'http' || (has(env.SMS_HTTP_BALANCE_URL) && has(env.SMS_HTTP_BALANCE_PATH)), 'خواندن اعتبار پنل پیامک (هشدار پیش از تمام شدن)',
        'SMS_HTTP_BALANCE_URL و SMS_HTTP_BALANCE_PATH را بگذارید', false);
    }
    add(has(env.OPS_ALERT_WEBHOOK_URL) || env.OWNER_NOTIFICATIONS_ENABLED === 'true', 'کسی از مشکل‌ها خبردار می‌شود',
      'OWNER_NOTIFICATIONS_ENABLED=true (پیامک به مالک) یا OPS_ALERT_WEBHOOK_URL', false);
  }
  return out;
}

/**
 * Connections at their busiest (pure, tested): every web copy's pool, and the worker (up to 4 ticks at once, each a job
 * working on JOB_CONCURRENCY stores plus its own connection), within the server's limit less a few kept for admins
 * and migrations. Many stores are the reason to raise JOB_CONCURRENCY; this says when the database cannot take it.
 */
export function connectionBudget(env, maxConnections, reserved = 3) {
  const int = (v, d, lo, hi) => { const n = Number(v); return Number.isInteger(n) && n >= lo && n <= hi ? n : d; };
  const web = int(env.WEB_REPLICAS, 1, 1, 100) * int(env.DB_POOL_MAX, 5, 1, 1000);
  const worker = 4 * (1 + int(env.JOB_CONCURRENCY, 4, 1, 16));
  const need = web + worker;
  const room = maxConnections - reserved - 5;
  return { web, worker, need, room, ok: need <= room };
}

/** The database checks: logins without superpowers, migrations applied, login hook and RLS in place. */
async function dbChecks(env) {
  const out = [];
  const add = (ok, text, fix, required = true) => out.push({ ok: !!ok, required, text, fix });
  for (const [k, role] of [['RUNTIME_DATABASE_URL', 'app_runtime'], ['JOBS_DATABASE_URL', 'app_jobs']]) {
    if (!has(env[k])) continue;
    const c = new pg.Client({ connectionString: env[k], connectionTimeoutMillis: 10_000 });
    try {
      await c.connect();
      const r = (await c.query('SELECT current_user AS u, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user')).rows[0];
      add(r.u === role && !r.rolsuper && !r.rolbypassrls, `${k}: ورود ${r.u} بدون دسترسی مدیر`, `رشته اتصال باید با کاربر ${role} باشد، نه postgres`);
    } catch (e) {
      add(false, `${k}: اتصال به پایگاه داده`, `پایگاه داده جواب نداد (${e.code ?? e.message.slice(0, 60)}); آدرس، رمز و اجازه اتصال از بیرون را بررسی کنید`);
    } finally { await c.end().catch(() => {}); }
  }
  if (has(env.DATABASE_URL)) {
    const c = new pg.Client({ connectionString: env.DATABASE_URL, connectionTimeoutMillis: 10_000 });
    try {
      await c.connect();
      const files = readdirSync(new URL('../supabase/migrations/', import.meta.url)).filter((f) => /^\d{14}_.+\.sql$/.test(f)).length;
      const applied = Number((await c.query('SELECT count(*) AS n FROM app_meta.schema_migrations').catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n);
      add(applied === files, `مایگریشن‌ها: ${applied} از ${files}`, 'npm run migrate (یا Actions → migrate در GitHub)');
      if (env.SIGNUP_ENABLED === 'true') {
        const priced = Number((await c.query('SELECT count(*) AS n FROM public.billing_plans WHERE active').catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n);
        add(priced > 0, 'قیمت اشتراک تعیین شده', "UPDATE public.billing_plans SET monthly_toman = <قیمت ماهانه به تومان>, active = true WHERE key = 'standard';", false);
      }
      if (env.AUTH_PROVIDER === 'local') {
        const owners = Number((await c.query(`SELECT count(*) AS n FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
          WHERE m.role = 'owner' AND m.status = 'active' AND u.disabled_at IS NULL`).catch(() => ({ rows: [{ n: 0 }] }))).rows[0].n);
        add(owners > 0, 'دست‌کم یک مالک برای ورود ایمیلی', 'npm run users:add -- --email <ایمیل مالک> --new-seller "نام فروشگاه"');
      } else {
        const hook = (await c.query("SELECT to_regprocedure('public.custom_access_token_hook(jsonb)') IS NOT NULL AS ok")).rows[0].ok;
        add(hook, 'قلاب ورود (custom_access_token_hook)', 'Supabase → Authentication → Hooks → Custom Access Token → public.custom_access_token_hook');
      }
      const lim = (await c.query("SELECT current_setting('max_connections')::int AS max, current_setting('superuser_reserved_connections')::int AS res")).rows[0];
      const b = connectionBudget(env, lim.max, lim.res);
      add(b.ok, `اتصال‌های پایگاه داده: بیشترین نیاز ${b.need} (وب ${b.web}، worker ${b.worker}) از ${b.room} جای آزاد`,
        'max_connections سرور را بالا ببرید، یا DB_POOL_MAX / WEB_REPLICAS / JOB_CONCURRENCY را کم کنید، یا جلوی پایگاه داده pooler (PgBouncer در حالت transaction) بگذارید (docs/operations.md)', false);
      const noRls = Number((await c.query(`SELECT count(*) AS n FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind = 'r' AND n.nspname = 'public' AND NOT c.relrowsecurity`)).rows[0].n);
      add(noRls === 0, `جداسازی فروشگاه‌ها (RLS) روی همه جدول‌ها${noRls ? `: ${noRls} جدول بدون RLS` : ''}`, 'npm run audit:rls و اجرای کامل مایگریشن‌ها');
    } catch (e) {
      add(false, 'DATABASE_URL: اتصال مدیر', `پایگاه داده جواب نداد (${e.code ?? e.message.slice(0, 60)})`);
    } finally { await c.end().catch(() => {}); }
  }
  return out;
}

async function main() {
  const web = !process.argv.includes('--worker'), worker = !process.argv.includes('--web');
  const checks = [...envChecks(process.env, { web, worker }), ...await dbChecks(process.env)];
  if (worker && (process.env.MESSAGING_ENABLED === 'true' || process.env.OWNER_NOTIFICATIONS_ENABLED === 'true')) {
    const p = (() => { try { return providerFromEnv(process.env); } catch { return null; } })();
    if (typeof p?.balance === 'function') {
      const b = await p.balance();
      checks.push({ ok: b.ok, required: true, text: b.ok ? `اعتبار پنل پیامک: ${b.creditToman.toLocaleString('fa-IR')} تومان` : 'خواندن اعتبار پنل پیامک',
        fix: 'کلید API یا دسترسی شبکه سرور به پنل پیامک را بررسی کنید' });
    }
  }
  for (const c of checks) console.log(`${c.ok ? '✓' : c.required ? '✗' : '!'} ${c.text}${c.ok ? '' : `\n    ← ${c.fix}`}`);
  const failed = checks.filter((c) => !c.ok && c.required).length;
  console.log(failed ? `\n${failed} مورد لازم مانده است.` : '\nهمه موارد لازم آماده است.');
  if (failed) process.exitCode = 1;
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ deploy-check: ${e.message}`); process.exit(1); });
