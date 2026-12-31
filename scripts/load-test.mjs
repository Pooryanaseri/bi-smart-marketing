#!/usr/bin/env node
// Load test (docs/operations.md): does the platform hold with many stores? Three steps, each optional:
//
//   1. --stores N   build N synthetic stores (Persian sample data, fixed seed) through the real import path
//                   (import_batch as each store's owner): products, customers, 12 months of invoices
//                   size: --orders (a month, 300) --customers (1500) --products (150); --parallel K stores at once
//   2. --jobs       run the whole nightly chain (npm run job:nightly's jobs) and time each job
//   3. --http URL   K simulated users open the main pages for S seconds (local login tokens) and report latency;
//                   URL may list several copies of the web app, comma-separated (users are spread over them)
//
//   LOAD_DATABASE_URL=postgres://bi_dev:…@localhost/bi_load  npm run ops:load-test -- --stores 20 --jobs
//   … npm run ops:load-test -- --http http://localhost:3000 --users 20 --seconds 60
//
// Only a scratch database: its name must contain load, test, ci or scratch. Never production.
// Synthetic data only (GR: no real customer data); the report holds timings and counts.
import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import pg from 'pg';
import { isMain } from './lib/is-main.mjs';
import { signHs256, DEMO_ISSUER } from '../src/lib/session-tokens.mjs';

const arg = (k, d) => { const i = process.argv.indexOf(k); return i >= 0 ? process.argv[i + 1] : d; };

/** A scratch database only (pure, tested). */
export function scratchOnly(url) {
  try {
    const name = new URL(url).pathname.slice(1);
    return /(load|test|ci|scratch)/i.test(name);
  } catch { return false; }
}

/** Deterministic random numbers (mulberry32), so two runs build the same stores. */
export function rng(seed) {
  let a = seed >>> 0;
  return () => { a = (a + 0x6d2b79f5) >>> 0; let t = a; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
}

/** Percentiles of a list of milliseconds (pure, tested). */
export function percentiles(ms) {
  const s = [...ms].sort((x, y) => x - y);
  const at = (p) => (s.length ? s[Math.min(s.length - 1, Math.ceil((p / 100) * s.length) - 1)] : 0);
  return { n: s.length, p50: at(50), p95: at(95), max: s.at(-1) ?? 0 };
}

const FIRST = ['مریم', 'علی', 'زهرا', 'رضا', 'فاطمه', 'حسین', 'سارا', 'محمد', 'نرگس', 'امیر', 'لیلا', 'مهدی'];
const LAST = ['احمدی', 'محمدی', 'حسینی', 'رضایی', 'کریمی', 'موسوی', 'جعفری', 'صادقی', 'رحیمی', 'نوری'];
const GOODS = ['شال', 'کیف', 'کفش', 'پیراهن', 'شلوار', 'کمربند', 'جوراب', 'مانتو', 'کلاه', 'دستکش', 'ساعت', 'عینک'];
const ADJ = ['نخی', 'چرمی', 'پشمی', 'کتان', 'طرح‌دار', 'ساده', 'زمستانی', 'تابستانی'];

/** One synthetic store's import rows (pure, deterministic). */
export function storeRows(i, { months = 12, ordersPerMonth = 300, products = 150, customers = 1500, end = new Date('2026-10-01T12:00:00Z') } = {}) {
  const r = rng(1000 + i);
  const pick = (a) => a[Math.floor(r() * a.length)];
  const prod = Array.from({ length: products }, (_, k) => {
    const cost = Math.round((100 + r() * 900) * 1000);
    return { sku: `L${i}-P${k}`, name: `${pick(GOODS)} ${pick(ADJ)} ${k}`, category: pick(GOODS), cost_price: cost, sale_price: Math.round(cost * (1.3 + r() * 0.7) / 1000) * 1000 };
  });
  const cust = Array.from({ length: customers }, (_, k) => ({
    code: `L${i}-C${k}`, first_name: pick(FIRST), last_name: pick(LAST), phone: `0912${String(1000000 + i * 10000 + k).slice(-7)}`,
    consent_sms: r() < 0.6 ? 'بله' : 'خیر',
  }));
  const inv = [];
  const total = months * ordersPerMonth;
  for (let n = 0; n < total; n++) {
    const at = new Date(end.getTime() - Math.floor(r() * months * 30 * 86_400_000));
    // a few customers buy often (as in real stores); a third of sales have no customer
    const c = r() < 0.33 ? '' : cust[Math.floor(customers * r() ** 2.2)].code;
    const status = r() < 0.03 ? 'cancelled' : 'completed';
    // one row per invoice with its items, as the CSV import sends it (one product once per invoice)
    const items = new Map();
    for (let l = 1 + Math.floor(r() ** 2 * 4); l > 0; l--) {
      const p = prod[Math.floor(products * r() ** 1.6)];
      if (!items.has(p.sku)) items.set(p.sku, { sku: p.sku, quantity: 1 + Math.floor(r() ** 3 * 3), unit_price: p.sale_price });
    }
    inv.push({ order_number: `L${i}-F${n}`, ...(c ? { customer_code: c } : {}), status, purchased_at: at.toISOString().slice(0, 16).replace('T', ' '),
      shipping_cost: 0, tax_amount: 0, items: [...items.values()] });
  }
  return { products: prod, customers: cust, invoices: inv };
}

/** Build stores 0..n-1, `parallel` at a time (each worker its own connection; a store already built is topped up idempotently). */
async function buildStores(url, n, opts, parallel = 1) {
  const out = [];
  let next = 0;
  await Promise.all(Array.from({ length: Math.max(1, Math.min(parallel, n)) }, async () => {
    const c = new pg.Client({ connectionString: url });
    await c.connect();
    try {
      for (let i = next++; i < n; i = next++) out.push(await buildStore(c, i, n, opts));
    } finally { await c.end(); }
  }));
  return out.sort((a, b) => a.store - b.store);
}

async function buildStore(c, i, n, opts) {
  const t0 = Date.now();
  const name = `فروشگاه آزمون بار ${i + 1}`;
  let seller = (await c.query('SELECT id FROM public.sellers WHERE name = $1', [name])).rows[0]?.id;
  const owner = `00000000-0000-4000-8000-${String(100000000000 + i).slice(-12)}`;
  if (!seller) {
    seller = (await c.query('INSERT INTO public.sellers (name) VALUES ($1) RETURNING id', [name])).rows[0].id;
    await c.query("INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default) VALUES ($1, $2, 'owner', 'active', true)", [seller, owner]);
  }
  // Small, medium and busy shops share the exact same import route.
  const multiplier = opts.mixed ? [1, 3, 10][i % 3] : 1;
  const rows = storeRows(i, { ...opts, ordersPerMonth: opts.pilot ? ([1000,10000,100000][i] ?? 30) : opts.ordersPerMonth * multiplier,
    customers: opts.pilot?(i<3?500:25):opts.customers * multiplier, products: opts.products * multiplier });
  const claims = JSON.stringify({ sub: owner, role: 'authenticated', seller_id: seller, seller_role: 'owner' });
  for (const [kind, list] of [['products', rows.products], ['customers', rows.customers], ['invoices', rows.invoices]]) {
    for (let k = 0; k < list.length; k += 5000) {
      await c.query('BEGIN');
      await c.query('SET LOCAL ROLE authenticated');
      await c.query("SELECT set_config('request.jwt.claims', $1, true)", [claims]);
      const res = (await c.query('SELECT public.import_batch($1, $2, $3::jsonb) AS r', [kind, `load-${i}-${kind}-${k}`, JSON.stringify(list.slice(k, k + 5000))])).rows[0].r;
      await c.query('COMMIT');
      // a load test on rejected rows measures nothing: stop and say why
      if (Number(res.rejected) > 0) throw new Error(`${kind}: ${res.rejected} of ${res.rows} rows rejected by the import`);
    }
  }
  const inv = rows.invoices.length;
  console.log(`✓ store ${i + 1}/${n}: ${inv} invoices in ${((Date.now() - t0) / 1000).toFixed(1)} s`);
  return { store: i + 1, seller, owner, invoices: inv, seconds: (Date.now() - t0) / 1000 };
}

function runJobs(jobsUrl) {
  const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));
  const names = pkg.scripts['job:nightly'].split('&&').map((s) => s.trim().replace(/^npm run /, ''));
  const out = [];
  for (const name of names) {
    const t0 = Date.now();
    const r = spawnSync('npm', ['run', '-s', name], { env: { ...process.env, JOBS_DATABASE_URL: jobsUrl, DATABASE_URL: jobsUrl }, encoding: 'utf8' });
    out.push({ job: name, seconds: (Date.now() - t0) / 1000, ok: r.status === 0, tail: r.status === 0 ? '' : `${r.stderr ?? ''}${r.stdout ?? ''}`.trim().split('\n').slice(-2).join(' ') });
    console.log(`${r.status === 0 ? '✓' : '✗'} ${name}: ${((Date.now() - t0) / 1000).toFixed(1)} s`);
  }
  return out;
}

/** base: one app URL, or several separated by commas (copies of the web app; users are spread over them). */
async function httpLoad(base, owners, users, seconds) {
  const bases = base.split(',').map((b) => b.trim().replace(/\/$/, '')).filter(Boolean);
  if (!process.env.JWT_SECRET || process.env.JWT_SECRET.length < 32) throw new Error('JWT_SECRET (the server\'s) is needed for --http');
  if (process.argv.includes('--demo-sessions') && bases.some(b=>!['localhost','127.0.0.1','[::1]'].includes(new URL(b).hostname))) throw Error('Use a local scratch app for demo sessions');
  const pages = ['/', '/report', '/decisions', '/sell', '/customers', '/accounting'];
  const now = Math.floor(Date.now() / 1000);
  const tokens = owners.map((o) => signHs256({ sub: o.owner, role: 'authenticated', aud: 'authenticated', iss: process.argv.includes('--demo-sessions') ? DEMO_ISSUER : 'local-auth', seller_id: o.seller, seller_role: 'owner', iat: now, exp: now + 3600 }, process.env.JWT_SECRET));
  const times = {}, errors = {};
  const stopAt = Date.now() + seconds * 1000;
  await Promise.all(Array.from({ length: users }, async (_, u) => {
    let k = u;
    while (Date.now() < stopAt) {
      const path = pages[k++ % pages.length];
      const index=(u+Math.floor((k-u-1)/pages.length)*users)%tokens.length;
      const t0 = performance.now();
      try {
        const r = await fetch(bases[u % bases.length] + path, { headers: { cookie: `bi_session=${tokens[index]}` }, redirect: 'manual', signal: AbortSignal.timeout(30_000) });
        const body = await r.text();
        if (r.status !== 200 || body.includes('data-dgst=') || !body.includes('nav-title')) errors[path] = (errors[path] ?? 0) + 1;
      } catch { errors[path] = (errors[path] ?? 0) + 1; }
      (times[path] ??= []).push(performance.now() - t0);
    }
  }));
  return pages.map((p) => ({ page: p, ...percentiles(times[p] ?? []), errors: errors[p] ?? 0 }));
}

export function report({ stores, jobs, http }) {
  const L = ['# گزارش آزمون بار', ''];
  if (stores?.length) {
    L.push(`## ساختن ${stores.length} فروشگاه از مسیر ورود داده`, '', '| فروشگاه | فاکتور | ثانیه |', '|---|---|---|');
    for (const s of stores) L.push(`| ${s.store} | ${s.invoices} | ${s.seconds.toFixed(1)} |`);
    L.push('');
  }
  if (jobs?.length) {
    const sum = jobs.reduce((a, j) => a + j.seconds, 0);
    L.push(`## چرخه شبانه: ${sum.toFixed(0)} ثانیه`, '', '| کار | ثانیه | نتیجه |', '|---|---|---|');
    for (const j of [...jobs].sort((a, b) => b.seconds - a.seconds)) L.push(`| ${j.job} | ${j.seconds.toFixed(1)} | ${j.ok ? 'سالم' : `خطا: ${j.tail.replace(/\|/g, '/')}`} |`);
    L.push('');
  }
  if (http?.length) {
    L.push('## صفحه‌ها (میلی‌ثانیه)', '', '| صفحه | درخواست | میانه | p95 | بیشینه | خطا |', '|---|---|---|---|---|---|');
    for (const h of http) L.push(`| ${h.page} | ${h.n} | ${h.p50.toFixed(0)} | ${h.p95.toFixed(0)} | ${h.max.toFixed(0)} | ${h.errors} |`);
    L.push('');
  }
  return L.join('\n');
}

async function main() {
  const url = process.env.LOAD_DATABASE_URL?.trim();
  if (!url || !scratchOnly(url)) {
    console.error('❌ LOAD_DATABASE_URL must point at a scratch database (its name contains load, test, ci or scratch), never production.');
    process.exit(2);
  }
  const n = Number(arg('--stores', 0));
  const opts = { mixed: process.argv.includes('--store-mix'), months: Number(arg('--months', 12)), ordersPerMonth: Number(arg('--orders', 300)),
    customers: Number(arg('--customers', 1500)), products: Number(arg('--products', 150)) };
  if(process.argv.includes('--pilot-mix')) {
    if(n!==100)throw Error('--pilot-mix requires --stores 100 and an empty load cohort');
    const db = new pg.Client({connectionString:url});await db.connect();
    try{
      if((await db.query("select 1 from public.sellers where name like 'فروشگاه آزمون بار %' limit 1")).rowCount)throw Error('Use a fresh scratch database');
    }finally{await db.end()}
    Object.assign(opts,{pilot:true,months:1,products:20,end:new Date()});
  }
  const stores = n > 0 ? await buildStores(url, n, opts, Number(arg('--parallel', 1))) : [];
  let jobs = [];
  if (process.argv.includes('--jobs')) {
    const jobsUrl = process.env.LOAD_JOBS_DATABASE_URL?.trim();
    if (!jobsUrl || !scratchOnly(jobsUrl)) { console.error('❌ --jobs needs LOAD_JOBS_DATABASE_URL (login app_jobs on the same scratch database).'); process.exit(2); }
    jobs = runJobs(jobsUrl);
  }
  let http = [];
  if (arg('--http')) {
    const c = new pg.Client({ connectionString: url }); await c.connect();
    const owners = (await c.query(`SELECT m.seller_id AS seller, m.user_id AS owner FROM public.seller_members m JOIN public.sellers s ON s.id = m.seller_id
      WHERE s.name LIKE 'فروشگاه آزمون بار %' AND m.role = 'owner' AND m.status = 'active'`)).rows;
    await c.end();
    if (!owners.length) { console.error('❌ no load-test stores yet: run with --stores first'); process.exit(2); }
    http = await httpLoad(arg('--http'), owners, Number(arg('--users', 10)), Number(arg('--seconds', 30)));
  }
  const md = report({ stores, jobs, http });
  console.log(`\n${md}`);
  if (arg('--out')) writeFileSync(arg('--out'), md);
  if (jobs.some((j) => !j.ok) || http.some((h) => h.errors > 0)) process.exitCode = 1;
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ load-test: ${e.message}`); process.exit(1); });
