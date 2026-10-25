#!/usr/bin/env node
// The app's operator (0119): who sets the subscription price, the discounts by length and the discount codes
// (/admin). Runs with the admin DATABASE_URL. The operator logs in like anyone else, so they need a store
// membership; without one, an internal store "مدیریت سرویس" is created for them (it is never billed).
//
//   npm run operator:add -- --email you@example.ir     (or --phone 0912…, or --user <uuid> for a Supabase user)
//   npm run operator:add -- --email you@example.ir --remove
import pg from 'pg';
import { databaseUrl } from './lib/db-guard.mjs';
import { isMain } from './lib/is-main.mjs';

const arg = (k) => { const i = process.argv.indexOf(k); return i >= 0 ? process.argv[i + 1] : undefined; };

async function main() {
  const email = arg('--email')?.trim().toLowerCase(), phone = arg('--phone')?.trim(), user = arg('--user');
  if ([email, phone, user].filter(Boolean).length !== 1) { console.error('❌ give exactly one of --email, --phone, --user'); process.exit(2); }
  const c = new pg.Client({ connectionString: databaseUrl() });
  await c.connect();
  try {
    await c.query('BEGIN');
    let id = user;
    if (email || phone) {
      const hasPhone = (await c.query("SELECT 1 FROM information_schema.columns WHERE table_name = 'local_users' AND column_name = 'phone'")).rowCount > 0;
      if (phone && !hasPhone) throw new Error('phone login is not migrated yet');
      const row = email
        ? (await c.query('INSERT INTO public.local_users (email) VALUES ($1) ON CONFLICT (email) DO UPDATE SET email = EXCLUDED.email RETURNING id', [email])).rows[0]
        : (await c.query("SELECT id FROM public.local_users WHERE phone = app.normalize_phone($1)", [phone])).rows[0]
          ?? (await c.query('INSERT INTO public.local_users (phone) VALUES (app.normalize_phone($1)) RETURNING id', [phone])).rows[0];
      id = row.id;
    }
    if (!/^[0-9a-f-]{36}$/i.test(id ?? '')) throw new Error('--user must be a uuid');
    if (process.argv.includes('--remove')) {
      await c.query('DELETE FROM public.platform_operators WHERE user_id = $1', [id]);
      await c.query('COMMIT');
      console.log(`✓ ${email ?? phone ?? id} is no longer an operator`);
      return;
    }
    await c.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [id]);
    if (!(await c.query("SELECT 1 FROM public.seller_members WHERE user_id = $1 AND status = 'active'", [id])).rowCount) {
      const s = (await c.query("INSERT INTO public.sellers (name) VALUES ('مدیریت سرویس') RETURNING id")).rows[0].id;
      await c.query("INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default) VALUES ($1, $2, 'owner', 'active', true)", [s, id]);
    }
    await c.query('COMMIT');
    console.log(`✓ ${email ?? phone ?? id} is an operator: log in and open /admin`);
  } catch (e) {
    await c.query('ROLLBACK').catch(() => {});
    throw e;
  } finally { await c.end(); }
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ operator:add: ${e.message}`); process.exit(1); });
