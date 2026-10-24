#!/usr/bin/env node
// The first login for the local email login (AUTH_PROVIDER=local, migration 0115): after that the owner adds the
// rest of the team in the app (/team).
//
//   npm run users:add -- --email owner@example.ir --new-seller "فروشگاه نمونه"          # a new store and its owner
//   npm run users:add -- --email a@example.ir --seller <seller uuid> --role staff       # into an existing store
//
// Runs with the admin DATABASE_URL (like migrate). Idempotent: running it again changes nothing but the role.
import pg from 'pg';
import { databaseUrl } from './lib/db-guard.mjs';
import { isMain } from './lib/is-main.mjs';

const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,255}\.[^\s@]{2,}$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** The arguments (pure, tested): { email, role, seller | newSeller } or { error }. */
export function parseArgs(argv) {
  const get = (k) => { const i = argv.indexOf(k); return i >= 0 ? argv[i + 1] : undefined; };
  const email = get('--email')?.trim().toLowerCase();
  const role = get('--role') ?? 'owner';
  const seller = get('--seller');
  const newSeller = get('--new-seller')?.trim();
  if (!email || !EMAIL_RE.test(email)) return { error: '--email <address> is required' };
  if (role !== 'owner' && role !== 'staff') return { error: '--role must be owner or staff' };
  if (!!seller === !!newSeller) return { error: 'give exactly one of --seller <uuid> or --new-seller "name"' };
  if (seller && !UUID_RE.test(seller)) return { error: '--seller must be a uuid' };
  return { email, role, seller, newSeller };
}

async function main() {
  const a = parseArgs(process.argv.slice(2));
  if (a.error) { console.error(`❌ ${a.error}`); process.exit(2); }
  const c = new pg.Client({ connectionString: databaseUrl() });
  await c.connect();
  try {
    await c.query('BEGIN');
    let seller = a.seller;
    if (a.newSeller) {
      seller = (await c.query('INSERT INTO public.sellers (name) VALUES ($1) RETURNING id', [a.newSeller])).rows[0].id;
    } else if (!(await c.query('SELECT 1 FROM public.sellers WHERE id = $1', [seller])).rowCount) {
      throw new Error(`no store with id ${seller}`);
    }
    await c.query('INSERT INTO public.local_users (email) VALUES ($1) ON CONFLICT (email) DO NOTHING', [a.email]);
    const user = (await c.query('SELECT id FROM public.local_users WHERE email = $1', [a.email])).rows[0].id;
    await c.query(`INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
      VALUES ($1, $2, $3, 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = $2 AND x.status = 'active' AND x.is_default))
      ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active'`, [seller, user, a.role]);
    await c.query('COMMIT');
    console.log(`✓ ${a.email} (${a.role}) → store ${seller}`);
    console.log('  log in at /login with this email; the code arrives by email (SMTP_URL)');
  } catch (e) {
    await c.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    await c.end();
  }
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ users:add: ${e.message}`); process.exit(1); });
