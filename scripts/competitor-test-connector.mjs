#!/usr/bin/env node
// Try one competitor-price API configuration before turning the connector on (migration 0039).
// Makes exactly one HTTPS request with the http_json adapter and prints what it parsed. Writes
// nothing, reads no database. Run it only for a source whose use is legally cleared.
//
//   COMPETITOR_EXAMPLE_KEY=... \
//   COMPETITOR_SECRET_BINDINGS='{"COMPETITOR_EXAMPLE_KEY":{"sellers":["<seller uuid>"],"hosts":["api.example.ir"]}}' \
//   node scripts/competitor-test-connector.mjs \
//     --config=connector.json --seller=<seller uuid> --identifier=12345 [--url=https://shop.example/p/1] --confirm
//
// The same rules as the worker: the key is sent only where the operator's binding allows it, and only
// to a public address.
//
// connector.json is the same object the owner stores with set_competitor_connector_config, e.g.
//   {"url_template": "https://api.example.ir/v1/products/{identifier}/price",
//    "auth": {"type": "header", "name": "X-Api-Key", "secret_env": "COMPETITOR_EXAMPLE_KEY"},
//    "price_path": "data.price", "availability_path": "data.stock", "currency": "IRR"}
import { readFile } from 'node:fs/promises';
import { ADAPTERS } from './jobs/competitor-checks.mjs';

const arg = (n) => process.argv.find((a) => a.startsWith(`--${n}=`))?.slice(n.length + 3);
if (!process.argv.includes('--confirm')) {
  console.error('Add --confirm: this makes one real request to the configured API (legally cleared sources only).');
  process.exit(2);
}
const config = JSON.parse(await readFile(arg('config') ?? '', 'utf8'));
const check = { competitor_product_identifier: arg('identifier') ?? null, source_url: arg('url') ?? null, config };
try {
  const r = await ADAPTERS.http_json(check, process.env, { sellerId: arg('seller') ?? null });
  console.log(`✓ price ${r.price} toman, availability ${r.availability}`);
} catch (e) {
  console.error(`✗ ${e.message}`);
  process.exit(1);
}
