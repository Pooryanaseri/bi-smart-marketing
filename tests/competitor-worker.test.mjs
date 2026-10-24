// The competitor worker (scripts/jobs/competitor-checks.mjs): kill switch, fixture adapter, and per-check reporting.
// No database and no network: a fake client records the SQL the worker sends.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { ADAPTERS, buildRequest, crawlerEnabled, fetchJson, getPath, guardedLookup, isBlockedAddress, mapAvailability, parsePrice, runSeller } from '../scripts/jobs/competitor-checks.mjs';

test('the global kill switch is off unless exactly "true"', () => {
  for (const v of [undefined, '', 'false', '1', 'TRUE', 'yes']) assert.equal(crawlerEnabled({ COMPETITOR_CRAWLER_ENABLED: v }), false, String(v));
  assert.equal(crawlerEnabled({ COMPETITOR_CRAWLER_ENABLED: 'true' }), true);
});

test('the fixture adapter reads a local file only', async () => {
  const dir = await mkdtemp(path.join(tmpdir(), 'comp-'));
  const file = path.join(dir, 'prices.json');
  await writeFile(file, JSON.stringify({ 'https://example.test/a': { price: 1200, availability: 'in_stock' }, 'SKU-9': { price: 5, availability: 'weird' } }));
  const env = { COMPETITOR_FIXTURE_FILE: file };
  assert.deepEqual(await ADAPTERS.fixture({ source_url: 'https://example.test/a' }, env), { price: 1200, availability: 'in_stock' });
  assert.deepEqual(await ADAPTERS.fixture({ competitor_product_identifier: 'SKU-9' }, env), { price: 5, availability: 'unknown' });
  await assert.rejects(ADAPTERS.fixture({ source_url: 'https://example.test/none' }, env), /not found/);
  await assert.rejects(ADAPTERS.fixture({ source_url: 'x' }, {}), /COMPETITOR_FIXTURE_FILE/);
  assert.deepEqual(Object.keys(ADAPTERS), ['fixture', 'web_page', 'http_json'], 'a generic API adapter, and public pages read only from their structured data (0104)');
});

test('each claimed check is reported once: success with the price, an unknown source as a failure (no throw)', async () => {
  const sent = [];
  const claimed = [
    { check_id: 'c1', source: 'fixture', source_url: 'u1' },
    { check_id: 'c2', source: 'torob', source_url: 'https://torob.test/x' },
  ];
  const client = { async query(sql, params) {
    sent.push([sql, params]);
    if (sql.includes('claim_competitor_checks')) return { rows: claimed };
    if (sql.includes('enqueue_due_competitor_checks')) return { rows: [{ r: { queued: 3 } }] };
    return { rows: [] };
  } };
  const adapters = { fixture: async () => ({ price: 99, availability: 'in_stock' }) };
  const r = await runSeller(client, '00000000-0000-0000-0000-000000000001', { adapters, env: {} });
  assert.deepEqual(r, { queued: 3, claimed: 2, done: 1, failed: 1 });
  const done = sent.filter(([sql]) => sql.includes('complete_competitor_check')).map(([, p]) => p);
  assert.deepEqual(done[0], ['c1', true, 99, 'in_stock', null]);
  assert.deepEqual(done[1].slice(0, 4), ['c2', false, null, null]);
  assert.match(done[1][4], /no adapter "torob"/);
  assert.ok(sent.filter(([sql]) => sql === 'SET LOCAL ROLE app_worker').length >= 3, 'every transaction runs as the worker');
});

const CONFIG = {
  url_template: 'https://api.example.test/v1/products/{identifier}/price',
  auth: { type: 'header', name: 'X-Api-Key', secret_env: 'COMPETITOR_TEST_KEY' },
  price_path: 'data.offers[0].price', availability_path: 'data.offers[0].stock', currency: 'IRR', timeout_ms: 1000, max_response_kb: 4,
};
const SELLER = '11111111-1111-4111-8111-111111111111', OTHER = '22222222-2222-4222-8222-222222222222';
/** the platform operator's binding: this key, for this seller, on this host only (review C-1) */
const BIND = JSON.stringify({ COMPETITOR_TEST_KEY: { sellers: [SELLER], hosts: ['api.example.test'] } });
/** a fetch that records the request and answers with the given body / status / content type */
const fakeFetch = (body, { status = 200, type = 'application/json' } = {}) => {
  const calls = [];
  const f = async (url, init) => {
    calls.push({ url: String(url), init });
    return { ok: status >= 200 && status < 300, status, headers: new Map([['content-type', type]]), text: async () => (typeof body === 'string' ? body : JSON.stringify(body)) };
  };
  f.calls = calls;
  return f;
};

test('http_json: the configured request, the key from the environment only, the price by its path, IRR to toman', async () => {
  const env = { COMPETITOR_TEST_KEY: 'k-123', COMPETITOR_SECRET_BINDINGS: BIND };
  const f = fakeFetch({ data: { offers: [{ price: '۱۲٬۳۴۰٬۰۰۰', stock: 'موجود' }] } });
  const r = await ADAPTERS.http_json({ competitor_product_identifier: 'a b/1', config: CONFIG }, env, { fetchImpl: f, sellerId: SELLER });
  assert.deepEqual(r, { price: 1_234_000, availability: 'in_stock' });
  assert.equal(f.calls[0].url, 'https://api.example.test/v1/products/a%20b%2F1/price', 'the identifier is encoded: it cannot change the path or host');
  assert.equal(f.calls[0].init.headers['x-api-key'], 'k-123');
  assert.equal(f.calls[0].init.redirect, 'error', 'redirects are never followed');
  // a missing secret is an error that names the variable, never a value
  await assert.rejects(ADAPTERS.http_json({ competitor_product_identifier: '1', config: CONFIG }, { COMPETITOR_SECRET_BINDINGS: BIND }, { fetchImpl: f, sellerId: SELLER }), /COMPETITOR_TEST_KEY is not set/);
  // bearer and query auth
  assert.equal(buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, auth: { type: 'bearer', secret_env: 'COMPETITOR_TEST_KEY' } }, env, SELLER).headers.authorization, 'Bearer k-123');
  assert.equal(buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, auth: { type: 'query', name: 'key', secret_env: 'COMPETITOR_TEST_KEY' } }, env, SELLER).url.searchParams.get('key'), 'k-123');
  // the {url} placeholder cannot move the request to another host
  const viaUrl = buildRequest({ source_url: 'https://evil.test/@x' }, { ...CONFIG, url_template: 'https://api.example.test/lookup?u={url}', auth: { type: 'none' } }, env);
  assert.equal(viaUrl.url.host, 'api.example.test');
  assert.throws(() => buildRequest({}, CONFIG, env, SELLER), /lacks the identifier/);
});

test('http_json: one call per URL in a run; errors for status, rate limit, type, size, JSON and a missing price', async () => {
  const cache = new Map();
  const f = fakeFetch({ data: { offers: [{ price: 50_000, stock: true }] } });
  for (let i = 0; i < 3; i++) await ADAPTERS.http_json({ competitor_product_identifier: '7', config: { ...CONFIG, currency: 'IRT' } }, { COMPETITOR_TEST_KEY: 'k', COMPETITOR_SECRET_BINDINGS: BIND }, { fetchImpl: f, cache, sellerId: SELLER });
  assert.equal(f.calls.length, 1, 'cached within the run');
  const req = buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, auth: { type: 'none' } }, {});
  await assert.rejects(fetchJson(req, { fetchImpl: fakeFetch({}, { status: 500 }) }), /HTTP 500/);
  await assert.rejects(fetchJson(req, { fetchImpl: fakeFetch({}, { status: 429 }) }), /rate limited/);
  await assert.rejects(fetchJson(req, { fetchImpl: fakeFetch('<html>', { type: 'text/html' }) }), /not a JSON/);
  await assert.rejects(fetchJson(req, { fetchImpl: fakeFetch('x'.repeat(5000)), maxKb: 4 }), /larger than 4 KB/);
  await assert.rejects(fetchJson(req, { fetchImpl: fakeFetch('{bad') }), /invalid JSON/);
  const slow = async (_u, init) => new Promise((_, rej) => init.signal.addEventListener('abort', () => rej(Object.assign(new Error('aborted'), { name: 'AbortError' }))));
  await assert.rejects(fetchJson(req, { fetchImpl: slow, timeoutMs: 20 }), /timeout after 20 ms/);
  await assert.rejects(ADAPTERS.http_json({ competitor_product_identifier: '1', config: { ...CONFIG, auth: { type: 'none' } } }, {}, { fetchImpl: fakeFetch({ data: {} }) }), /no positive price/);
});

test('C-1: a secret goes only to the seller and host the operator bound it to; never to a tenant-chosen host', async () => {
  const env = { COMPETITOR_TEST_KEY: 'SELLER-A-REAL-KEY', COMPETITOR_SECRET_BINDINGS: BIND };
  const f = fakeFetch({ price: 1 });
  // another seller names the same env variable
  await assert.rejects(ADAPTERS.http_json({ competitor_product_identifier: '1', config: CONFIG }, env, { fetchImpl: f, sellerId: OTHER }), /not bound to this seller and host/);
  // the right seller, but a host of its own choosing
  const evil = { ...CONFIG, url_template: 'https://attacker.example/p?i={identifier}' };
  await assert.rejects(ADAPTERS.http_json({ competitor_product_identifier: '1', config: evil }, env, { fetchImpl: f, sellerId: SELLER }), /not bound/);
  // no binding at all
  await assert.rejects(ADAPTERS.http_json({ competitor_product_identifier: '1', config: CONFIG }, { COMPETITOR_TEST_KEY: 'k' }, { fetchImpl: f, sellerId: SELLER }), /not bound/);
  assert.equal(f.calls.length, 0, 'nothing was sent');
  assert.throws(() => buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, auth: { type: 'header', name: 'Host', secret_env: 'COMPETITOR_TEST_KEY' } }, env, SELLER), /not allowed/);
});

test('I-1 / M-1: no internal destinations (also after DNS), and the size cap holds while streaming', async () => {
  for (const host of ['127.0.0.1', '169.254.169.254', '[::1]', '10.0.0.5']) {
    assert.throws(() => buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, url_template: `https://${host}/{identifier}`, auth: { type: 'none' } }, {}), /not allowed/, host);
  }
  for (const ip of ['127.0.0.1', '10.1.2.3', '172.16.0.1', '192.168.1.1', '169.254.169.254', '100.64.0.1', '0.0.0.0', '::1', 'fd12::1', 'fe80::1', '::ffff:10.0.0.1', '::ffff:a00:1']) {
    assert.equal(isBlockedAddress(ip), true, ip);
  }
  assert.equal(isBlockedAddress('8.8.8.8'), false);
  // a name that resolves (or re-resolves) to an internal address is refused at connect time
  const fakeDns = (answers) => (_h, _o, cb) => cb(null, answers);
  const look = (answers, opts = {}) => new Promise((res) => guardedLookup('shop.test', opts, (err, a, fam) => res({ err, a, fam }), fakeDns(answers)));
  assert.equal((await look([{ address: '93.184.216.34', family: 4 }, { address: '127.0.0.1', family: 4 }])).err.code, 'EBLOCKED');
  assert.deepEqual(await look([{ address: '93.184.216.34', family: 4 }]), { err: null, a: '93.184.216.34', fam: 4 });
  // the real socket path: localhost resolves to loopback and is refused before any byte is sent
  await assert.rejects(fetchJson({ url: new URL('https://localhost:9/x'), headers: {} }, { timeoutMs: 2000 }), /destination address not allowed/);
  // streaming cap: a 50 MB body is cut at the cap, not buffered first
  let pulled = 0;
  const big = new ReadableStream({ pull(c) { pulled += 65536; c.enqueue(new Uint8Array(65536)); if (pulled >= 50 * 1024 * 1024) c.close(); } });
  const req = buildRequest({ competitor_product_identifier: '1' }, { ...CONFIG, auth: { type: 'none' } }, {});
  const streamFetch = async () => ({ ok: true, status: 200, headers: new Map([['content-type', 'application/json']]), body: big });
  await assert.rejects(fetchJson(req, { fetchImpl: streamFetch, maxKb: 4 }), /larger than 4 KB/);
  assert.ok(pulled < 1024 * 1024, `read ${pulled} bytes`);
  const declared = async () => ({ ok: true, status: 200, headers: new Map([['content-type', 'application/json'], ['content-length', '99999999']]), text: async () => assert.fail('must not read') });
  await assert.rejects(fetchJson(req, { fetchImpl: declared, maxKb: 4 }), /larger than 4 KB/);
});

test('parsing helpers', () => {
  assert.deepEqual([parsePrice(12), parsePrice('1,500'), parsePrice('۲۵۰٬۰۰۰'), parsePrice('٣٠٠'), parsePrice('-5'), parsePrice('abc'), parsePrice(0)],
    [12, 1500, 250000, 300, null, null, null]);
  assert.equal(getPath({ a: [{ b: { c: 3 } }] }, 'a[0].b.c'), 3);
  assert.equal(getPath({ a: 1 }, 'a.b.c'), undefined);
  assert.deepEqual([mapAvailability(true, {}), mapAvailability('Unavailable', {}), mapAvailability('X', { in_stock_values: ['x'] }), mapAvailability(null, {})],
    ['in_stock', 'out_of_stock', 'in_stock', 'unknown']);
});
