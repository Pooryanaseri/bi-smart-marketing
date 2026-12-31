#!/usr/bin/env node
import { discover } from '../lib/market-catalog.mjs';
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
//
// Security (review C-1 / I-1 / M-1):
// - a secret is sent only where the PLATFORM OPERATOR bound it, in the worker environment the tenant
//   cannot touch: COMPETITOR_SECRET_BINDINGS={"COMPETITOR_SHOP_KEY": {"sellers": ["<seller uuid>"],
//   "hosts": ["api.shop.ir"]}}. A tenant naming someone else's env variable, or another host, gets nothing.
// - no IP-literal hosts; every DNS answer is checked at connect time (the lookup of the socket itself,
//   so DNS rebinding cannot swap in another address) and loopback / private / link-local / CGNAT /
//   ULA / multicast / mapped addresses are refused.
// - the response size cap is applied while streaming (content-length first), not after buffering.
import dns from 'node:dns';
import https from 'node:https';
import net from 'node:net';
import { Readable } from 'node:stream';
import { readFile } from 'node:fs/promises';
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { extractPagePrice, toToman } from '../../src/lib/page-price.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0be';
const TIMEOUT_MS = 10_000;

export const crawlerEnabled = (env = process.env) => env.COMPETITOR_CRAWLER_ENABLED === 'true';

import { parsePrice } from '../../src/lib/price-parse.mjs';
export { parsePrice };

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

const BLOCKED = new net.BlockList();
for (const [a, p] of [['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8], ['169.254.0.0', 16], ['172.16.0.0', 12],
  ['192.0.0.0', 24], ['192.0.2.0', 24], ['192.168.0.0', 16], ['198.18.0.0', 15], ['198.51.100.0', 24], ['203.0.113.0', 24],
  ['224.0.0.0', 4], ['240.0.0.0', 4]]) BLOCKED.addSubnet(a, p, 'ipv4');
for (const [a, p] of [['::', 128], ['::1', 128], ['fc00::', 7], ['fe80::', 10], ['ff00::', 8], ['64:ff9b::', 96], ['2001:db8::', 32]]) BLOCKED.addSubnet(a, p, 'ipv6');

/** Not a public unicast address (IPv4-mapped / compatible IPv6 is checked as its IPv4). */
export function isBlockedAddress(ip) {
  const v = net.isIP(ip);
  if (v === 4) return BLOCKED.check(ip, 'ipv4');
  if (v === 6) {
    const m = ip.toLowerCase().match(/^::(?:ffff:)?(\d+\.\d+\.\d+\.\d+)$/);
    if (m) return BLOCKED.check(m[1], 'ipv4');
    const hex = ip.toLowerCase().match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
    if (hex) {
      const n = (parseInt(hex[1], 16) << 16 >>> 0) + parseInt(hex[2], 16);
      return BLOCKED.check([n >>> 24, (n >>> 16) & 255, (n >>> 8) & 255, n & 255].join('.'), 'ipv4');
    }
    return BLOCKED.check(ip, 'ipv6');
  }
  return true;
}

/** dns.lookup for the socket itself: refuses the connection if any answer is not a public address. */
export function guardedLookup(hostname, options, callback, lookup = dns.lookup) {
  if (typeof options === 'function') { callback = options; options = {}; }
  lookup(hostname, { ...options, all: true }, (err, addrs) => {
    if (err) return callback(err);
    if (!addrs.length || addrs.some((a) => isBlockedAddress(a.address))) {
      return callback(Object.assign(new Error('destination address not allowed'), { code: 'EBLOCKED' }));
    }
    return options.all ? callback(null, addrs) : callback(null, addrs[0].address, addrs[0].family);
  });
}

/** Operator-side secret bindings (never from the database). */
export function secretBindings(env = process.env) {
  if (!env.COMPETITOR_SECRET_BINDINGS) return {};
  try { return JSON.parse(env.COMPETITOR_SECRET_BINDINGS) ?? {}; } catch { throw new Error('COMPETITOR_SECRET_BINDINGS is not valid JSON'); }
}
const FORBIDDEN_HEADERS = new Set(['host', 'connection', 'content-length', 'transfer-encoding', 'cookie', 'proxy-authorization', 'te', 'upgrade']);

/** The request for one check: URL on the template's host only, and the auth from the environment. */
export function buildRequest(check, config, env = process.env, sellerId = check.seller_id) {
  const template = config.url_template;
  const tmplHost = new URL(template.replace(/\{(identifier|url)\}/g, 'x')).host;
  const url = template
    .replace('{identifier}', encodeURIComponent(check.competitor_product_identifier ?? ''))
    .replace('{url}', encodeURIComponent(check.source_url ?? ''));
  const u = new URL(url);
  if (u.protocol !== 'https:' || u.host !== tmplHost) throw new Error('request must stay on the configured https host');
  if (net.isIP(u.hostname.replace(/^\[|\]$/g, ''))) throw new Error('destination address not allowed');
  if ((template.includes('{identifier}') && !check.competitor_product_identifier) || (template.includes('{url}') && !check.source_url)) {
    throw new Error('the tracked offer lacks the identifier or URL this connector needs');
  }
  const headers = { accept: 'application/json', 'user-agent': 'bi-smart-marketing/price-check (+official API)' };
  const auth = config.auth ?? { type: 'none' };
  if (auth.type !== 'none') {
    const b = secretBindings(env)[auth.secret_env];
    if (!b || !Array.isArray(b.sellers) || !b.sellers.includes(sellerId) || !Array.isArray(b.hosts) || !b.hosts.includes(u.hostname)) {
      throw new Error(`secret ${auth.secret_env} is not bound to this seller and host by the platform operator`);
    }
    const secret = env[auth.secret_env];
    if (!secret) throw new Error(`secret ${auth.secret_env} is not set in the worker environment`);
    if (auth.type === 'header' && FORBIDDEN_HEADERS.has(String(auth.name).toLowerCase())) throw new Error('auth header name not allowed');
    if (auth.type === 'bearer') headers.authorization = `Bearer ${secret}`;
    else if (auth.type === 'header') headers[auth.name.toLowerCase()] = secret;
    else if (auth.type === 'query') u.searchParams.set(auth.name, secret);
  }
  return { url: u, headers };
}

/** A fetch-like GET over node:https whose socket uses guardedLookup; redirects are not followed. */
export function safeFetch(url, { headers, signal } = {}) {
  return new Promise((resolve, reject) => {
    const r = https.request(url, { method: 'GET', headers, lookup: guardedLookup, signal }, (res) => {
      resolve({
        status: res.statusCode, ok: res.statusCode >= 200 && res.statusCode < 300,
        headers: { get: (k) => { const v = res.headers[k.toLowerCase()]; return v == null ? null : String(v); } },
        body: Readable.toWeb(res),
      });
    });
    r.on('error', (e) => reject(e.code === 'EBLOCKED' ? Object.assign(new Error(e.message), { name: 'BlockedAddress' }) : e));
    r.end();
  });
}

/** Read at most maxBytes: refuse a larger content-length up front, then count bytes while streaming. */
async function readCapped(res, maxBytes) {
  const len = Number(res.headers.get('content-length'));
  if (Number.isFinite(len) && len > maxBytes) throw new Error(`response larger than ${maxBytes / 1024} KB`);
  if (!res.body?.getReader) {
    const t = await res.text();
    if (Buffer.byteLength(t) > maxBytes) throw new Error(`response larger than ${maxBytes / 1024} KB`);
    return t;
  }
  const reader = res.body.getReader(), chunks = [];
  let n = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    n += value.byteLength;
    if (n > maxBytes) { await reader.cancel().catch(() => {}); throw new Error(`response larger than ${maxBytes / 1024} KB`); }
    chunks.push(value);
  }
  return Buffer.concat(chunks.map((c) => Buffer.from(c))).toString('utf8');
}

/** GET a public HTML page: https on the connector's host only, no redirects, a timeout and a size cap (0104). */
export async function fetchPage(url, config, { fetchImpl = safeFetch } = {}) {
  const u = new URL(url);
  const host = u.hostname.toLowerCase();
  if (u.protocol !== 'https:' || u.username || u.password) throw new Error('the product link must be https without credentials');
  if (net.isIP(host.replace(/^\[|\]$/g, ''))) throw new Error('destination address not allowed');
  if (host !== config.host && host !== `www.${config.host}`) throw new Error(`the link is not on ${config.host}`);
  const timeoutMs = config.timeout_ms ?? 10000;
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    let res;
    try {
      res = await fetchImpl(u, { method: 'GET', headers: { accept: 'text/html', 'user-agent': 'bi-smart-marketing/price-check (owner-named competitor page)' },
        redirect: 'error', signal: ctl.signal });
    } catch (e) {
      if (e.name === 'BlockedAddress') throw new Error('destination address not allowed');
      throw new Error(e.name === 'AbortError' ? `timeout after ${timeoutMs} ms` : 'request failed');
    }
    if (res.status === 429) throw new Error('HTTP 429: rate limited by the site');
    if (res.status >= 300 && res.status < 400) throw new Error(`HTTP ${res.status}: the page moved; update the link`);
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    if (!/html/i.test(res.headers.get('content-type') ?? '')) throw new Error('not an HTML page');
    return await readCapped(res, (config.max_response_kb ?? 1536) * 1024);
  } finally {
    clearTimeout(timer);
  }
}

/** GET with a timeout, no redirects, JSON only, a size cap. Errors never contain the secret. */
export async function fetchJson(req, { timeoutMs = 8000, maxKb = 256, fetchImpl = safeFetch } = {}) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    let res;
    try {
      res = await fetchImpl(req.url, { method: 'GET', headers: req.headers, redirect: 'error', signal: ctl.signal });
    } catch (e) {
      if (e.name === 'BlockedAddress') throw new Error('destination address not allowed');
      throw new Error(e.name === 'AbortError' ? `timeout after ${timeoutMs} ms` : 'request failed');
    }
    if (res.status === 429) throw new Error('HTTP 429: rate limited by the source');
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    if (!/json/i.test(res.headers.get('content-type') ?? '')) throw new Error('not a JSON response');
    const text = await readCapped(res, maxKb * 1024);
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
  /** A competitor's public product page on the site the owner named (0104): the price from its structured data only. */
  async web_page(check, env = process.env, { fetchImpl = safeFetch, cache = new Map() } = {}) {
    const config = check.config ?? {};
    if (!check.source_url) throw new Error('the tracked offer has no product link');
    const key = `page:${check.source_url}`;
    if (!cache.has(key)) cache.set(key, fetchPage(check.source_url, config, { fetchImpl }));
    const hit = extractPagePrice(await cache.get(key), true);
    if (!hit) throw new Error('no price in the page\'s structured data (schema.org Product/Offer or product:price meta)');
    const currency = String(hit.currency ?? '').trim().toUpperCase();
    if ((!config.currency || config.currency === 'auto') && !/^(IRR|RIAL|ریال|IRT|TOMAN|تومان)$/.test(currency))
      throw new Error('واحد قیمت نامشخص است یا ریال و تومان نیست.');
    return { price: toToman(hit.price, currency, config.currency ?? 'auto'), availability: hit.availability };
  },
  /** An official JSON API, configured per connector (no code per source). */
  async http_json(check, env = process.env, { fetchImpl = safeFetch, cache = new Map(), sellerId = check.seller_id } = {}) {
    const config = check.config ?? {};
    const req = buildRequest(check, config, env, sellerId);
    const key = req.url.toString();
    if (!cache.has(key)) cache.set(key, fetchJson(req, { timeoutMs: config.timeout_ms ?? 8000, maxKb: config.max_response_kb ?? 256, fetchImpl }));
    const body = await cache.get(key);
    const raw = parsePrice(getPath(body, config.price_path));
    if (raw == null) throw new Error(`no positive price at ${config.price_path}`);
    const price = config.currency === 'IRR' ? Math.round(raw / 10) : raw;
    return { price, availability: config.availability_path ? mapAvailability(getPath(body, config.availability_path), config) : 'unknown' };
  },
};

const withTimeout = (p, ms) => {
  let t;
  return Promise.race([p, new Promise((_, rej) => { t = setTimeout(() => rej(new Error(`timeout after ${ms} ms`)), ms); })]).finally(() => clearTimeout(t));
};

/** One seller: claim due checks, fetch through the adapter, report each result (never throws for a single check). */
export async function runSeller(client, sellerId, { adapters = ADAPTERS, env = process.env, fetchImpl = safeFetch } = {}) {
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
      result = await withTimeout(adapter(c, env, { fetchImpl, cache, sellerId }), TIMEOUT_MS + 5_000);
    } catch (e) { error = String(e.message).slice(0, 300); }
    try {
      await inTx(() => client.query('SELECT public.complete_competitor_check($1, $2, $3, $4, $5)',
        [c.check_id, !error, result?.price ?? null, result?.availability ?? null, error]));
      stats[error ? 'failed' : 'done']++;
    } catch (e) {
      // one bad report must not strand the other claimed checks (their lease would expire)
      stats.failed++;
      console.error(`competitor check ${c.check_id}: could not record the result: ${e.message}`);
    }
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
    await forEachSeller(client, async (c, s) => {
      try {
        const r = await runSeller(c, s.id);
        if (process.env.KIMIA_MARKET_DISCOVERY === "true") await discover(c,s.id,fetchPage);
        console.log(`✓ ${s.name}: ${r.queued} queued as due, ${r.claimed} claimed, ${r.done} done, ${r.failed} failed (retried with backoff)`);
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    });
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ competitor-checks.mjs: ${e.message}`); process.exit(1); });
}
