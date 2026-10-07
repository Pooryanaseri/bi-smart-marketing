#!/usr/bin/env node
// Worker: competitor price checks from the queue (PDF §17; migration 0038).
//
//   COMPETITOR_CRAWLER_ENABLED=true node scripts/jobs/competitor-checks.mjs
//
// Kill switches: this global env flag (off unless exactly "true"), each seller's connector switch
// (POST /competitors/crawler/disable) and a per-connector circuit breaker in SQL. Connectors run only
// after the owner recorded a legal attestation. Rate limit, backoff and the circuit live in SQL
// (claim_competitor_checks / complete_competitor_check), so every worker instance shares them.
//
// Adapters (the connector row says which, migration 0039):
// - fixture:   a local JSON file (COMPETITOR_FIXTURE_FILE, {"<url or identifier>": {"price": 123,
//              "availability": "in_stock"}}); never touches the network. For tests and demos.
// - http_json: one generic adapter for an official JSON API, driven only by the connector config
//              (validated in SQL): GET <url_template> with {identifier} / {url} filled in, only on the
//              template's host, HTTPS, no redirects, a timeout and a response size cap; the API key is
//              read from the env variable the config names (auth.secret_env), never from the database
//              and never logged; the price and availability are read by dot paths; IRR becomes toman.
// A connector runs only when the owner enabled it with a legal attestation (SQL) AND this worker's
// global kill switch is on. See docs/competitor-connectors.md.
import { readFile } from 'node:fs/promises';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0be';
const TIMEOUT_MS = 10_000;

export const crawlerEnabled = (env = process.env) => env.COMPETITOR_CRAWLER_ENABLED === 'true';

const PERSIAN = '۰۱۲۳۴۵۶۷۸۹', ARABIC = '٠١٢٣٤٥٦٧٨٩';
/** A price from a JSON value: a number, or a string with Persian / Arabic digits and separators. */
export function parsePrice(v) {
  if (typeof v === 'number') return Number.isFinite(v) && v > 0 ? v : null;
  if (typeof v !== 'string') return null;
  const ascii = v.replace(/[۰-۹]/g, (d) => PERSIAN.indexOf(d)).replace(/[٠-٩]/g, (d) => ARABIC.indexOf(d)).replace(/[,٬،\s]/g, '');
  const n = /^\d+(\.\d+)?$/.test(ascii) ? Number(ascii) : NaN;
  return n > 0 ? n : null;
}

/** data.offers[0].price -> the value, or undefined. */
export function getPath(obj, path) {
  let cur = obj;
  for (const part of path.split('.')) {
    const m = part.match(/^([A-Za-z0-9_]+)(?:\[(\d+)\])?$/);
    if (!m || cur == null || typeof cur !== 'object') return undefined;
    cur = cur[m[1]];
    if (m[2] !== undefined) cur = Array.isArray(cur) ? cur[Number(m[2])] : undefined;
  }
  return cur;
}

export function mapAvailability(v, config) {
  if (v === true) return 'in_stock';
  if (v === false) return 'out_of_stock';
  const s = v == null ? '' : String(v).trim().toLowerCase();
  const inList = (config.in_stock_values ?? ['in_stock', 'instock', 'available', 'true', 'موجود']).map((x) => String(x).toLowerCase());
  const outList = (config.out_of_stock_values ?? ['out_of_stock', 'outofstock', 'unavailable', 'false', 'ناموجود']).map((x) => String(x).toLowerCase());
  return inList.includes(s) ? 'in_stock' : outList.includes(s) ? 'out_of_stock' : 'unknown';
}

/** The request for one check: URL on the template's host only, and the auth from the environment. */
export function buildRequest(check, config, env = process.env) {
  const template = config.url_template;
  const tmplHost = new URL(template.replace(/\{(identifier|url)\}/g, 'x')).host;
  const url = template
    .replace('{identifier}', encodeURIComponent(check.competitor_product_identifier ?? ''))
    .replace('{url}', encodeURIComponent(check.source_url ?? ''));
  const u = new URL(url);
  if (u.protocol !== 'https:' || u.host !== tmplHost) throw new Error('request must stay on the configured https host');
  if ((template.includes('{identifier}') && !check.competitor_product_identifier) || (template.includes('{url}') && !check.source_url)) {
    throw new Error('the tracked offer lacks the identifier or URL this connector needs');
  }
  const headers = { accept: 'application/json', 'user-agent': 'bi-smart-marketing/price-check (+official API)' };
  const auth = config.auth ?? { type: 'none' };
  if (auth.type !== 'none') {
    const secret = env[auth.secret_env];
    if (!secret) throw new Error(`secret ${auth.secret_env} is not set in the worker environment`);
    if (auth.type === 'bearer') headers.authorization = `Bearer ${secret}`;
    else if (auth.type === 'header') headers[auth.name.toLowerCase()] = secret;
    else if (auth.type === 'query') u.searchParams.set(auth.name, secret);
  }
  return { url: u, headers };
}

/** GET with a timeout, no redirects, JSON only, a size cap. Errors never contain the secret. */
export async function fetchJson(req, { timeoutMs = 8000, maxKb = 256, fetchImpl = fetch } = {}) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    let res;
    try {
      res = await fetchImpl(req.url, { method: 'GET', headers: req.headers, redirect: 'error', signal: ctl.signal });
    } catch (e) {
      throw new Error(e.name === 'AbortError' ? `timeout after ${timeoutMs} ms` : `request failed (${e.name ?? 'error'})`);
    }
    if (res.status === 429) throw new Error('HTTP 429: rate limited by the source');
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    if (!/json/i.test(res.headers.get('content-type') ?? '')) throw new Error('not a JSON response');
    const text = await res.text();
    if (text.length > maxKb * 1024) throw new Error(`response larger than ${maxKb} KB`);
    try { return JSON.parse(text); } catch { throw new Error('invalid JSON'); }
  } finally {
    clearTimeout(timer);
  }
}

export const ADAPTERS = {
  /** Local file only: for tests and demos. */
  async fixture(check, env = process.env) {
    if (!env.COMPETITOR_FIXTURE_FILE) throw new Error('COMPETITOR_FIXTURE_FILE is not set');
    const data = JSON.parse(await readFile(env.COMPETITOR_FIXTURE_FILE, 'utf8'));
    const hit = data[check.source_url] ?? data[check.competitor_product_identifier];
    if (!hit || !(Number(hit.price) > 0)) throw new Error('not found in fixture');
    return { price: Number(hit.price), availability: ['in_stock', 'out_of_stock'].includes(hit.availability) ? hit.availability : 'unknown' };
  },
  /** An official JSON API, configured per connector (no code per source). */
  async http_json(check, env = process.env, { fetchImpl = fetch, cache = new Map() } = {}) {
    const config = check.config ?? {};
    const req = buildRequest(check, config, env);
    const key = req.url.toString();
    if (!cache.has(key)) cache.set(key, fetchJson(req, { timeoutMs: config.timeout_ms ?? 8000, maxKb: config.max_response_kb ?? 256, fetchImpl }));
    const body = await cache.get(key);
    const raw = parsePrice(getPath(body, config.price_path));
    if (raw == null) throw new Error(`no positive price at ${config.price_path}`);
    const price = config.currency === 'IRR' ? Math.round(raw / 10) : raw;
    return { price, availability: config.availability_path ? mapAvailability(getPath(body, config.availability_path), config) : 'unknown' };
  },
};

const withTimeout = (p, ms) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`timeout after ${ms} ms`)), ms))]);

/** One seller: claim due checks, fetch through the adapter, report each result (never throws for a single check). */
export async function runSeller(client, sellerId, { adapters = ADAPTERS, env = process.env, fetchImpl = fetch } = {}) {
  const claims = JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId });
  const inTx = async (fn) => {
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      await client.query("SELECT set_config('request.jwt.claims', $1, true)", [claims]);
      const out = await fn();
      await client.query('COMMIT');
      return out;
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  };
  // the scheduled check: every tracked offer of an enabled connector older than its refresh interval
  const queued = await inTx(async () => (await client.query('SELECT public.enqueue_due_competitor_checks() AS r')).rows[0].r.queued);
  const checks = await inTx(async () => (await client.query('SELECT * FROM public.claim_competitor_checks(20)')).rows);
  const stats = { queued, done: 0, failed: 0 };
  const cache = new Map();          // one call per distinct URL in a run
  for (const c of checks) {
    let result = null, error = null;
    try {
      const adapter = adapters[c.adapter ?? c.source];
      if (!adapter) throw new Error(`no adapter "${c.adapter ?? c.source}" for source "${c.source}"`);
      result = await withTimeout(adapter(c, env, { fetchImpl, cache }), TIMEOUT_MS + 5_000);
    } catch (e) { error = String(e.message).slice(0, 300); }
    await inTx(() => client.query('SELECT public.complete_competitor_check($1, $2, $3, $4, $5)',
      [c.check_id, !error, result?.price ?? null, result?.availability ?? null, error]));
    stats[error ? 'failed' : 'done']++;
  }
  return { claimed: checks.length, ...stats };
}

async function main() {
  if (!crawlerEnabled()) {
    console.log('competitor crawler: global kill switch is off (COMPETITOR_CRAWLER_ENABLED != "true"); nothing checked');
    return;
  }
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id);
        console.log(`✓ ${s.name}: ${r.queued} queued as due, ${r.claimed} claimed, ${r.done} done, ${r.failed} failed (retried with backoff)`);
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => { console.error(`❌ competitor-checks.mjs: ${e.message}`); process.exit(1); });
}
