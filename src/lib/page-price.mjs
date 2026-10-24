// A product's price from a public product page (migration 0104): only what the page publishes as structured data
// (schema.org Product / Offer in JSON-LD, or product:price / itemprop="price" meta tags). Nothing is guessed from text.
import { parsePrice } from './price-parse.mjs';

const AVAIL_IN = /InStock|LimitedAvailability|OnlineOnly|InStoreOnly|PreOrder/i;
const AVAIL_OUT = /OutOfStock|SoldOut|Discontinued/i;

function* walk(node) {
  if (Array.isArray(node)) { for (const x of node) yield* walk(x); return; }
  if (!node || typeof node !== 'object') return;
  yield node;
  for (const k of ['@graph', 'offers', 'mainEntity', 'itemListElement']) if (node[k]) yield* walk(node[k]);
}
const typeOf = (o) => [].concat(o['@type'] ?? []).map(String);

function fromOffer(o) {
  const raw = o.price ?? o.lowPrice ?? o.priceSpecification?.price;
  const price = parsePrice(typeof raw === 'number' ? raw : String(raw ?? ''));
  if (price == null) return null;
  const a = String(o.availability ?? '');
  return { price, currency: o.priceCurrency ?? o.priceSpecification?.priceCurrency ?? null,
    availability: AVAIL_OUT.test(a) ? 'out_of_stock' : AVAIL_IN.test(a) ? 'in_stock' : 'unknown' };
}

const attr = (tag, name) => tag.match(new RegExp(`${name}\\s*=\\s*["']([^"']*)["']`, 'i'))?.[1] ?? null;

/**
 * @param {string} html
 * @returns {{ price: number, currency: string | null, availability: 'in_stock' | 'out_of_stock' | 'unknown', via: 'json-ld' | 'meta' } | null}
 */
export function extractPagePrice(html) {
  for (const m of html.matchAll(/<script[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    let data;
    try { data = JSON.parse(m[1].trim()); } catch { continue; }
    for (const o of walk(data)) {
      const t = typeOf(o);
      if (t.some((x) => /^(Offer|AggregateOffer)$/.test(x))) {
        const r = fromOffer(o);
        if (r) return { ...r, via: 'json-ld' };
      }
    }
  }
  const metas = [...html.matchAll(/<meta\b[^>]*>/gi)].map((x) => x[0]);
  const meta = (key) => metas.find((t) => [attr(t, 'property'), attr(t, 'name'), attr(t, 'itemprop')].includes(key));
  const p = meta('product:price:amount') ?? meta('og:price:amount') ?? meta('price');
  const price = p ? parsePrice(attr(p, 'content') ?? '') : null;
  if (price == null) return null;
  const c = meta('product:price:currency') ?? meta('og:price:currency') ?? meta('priceCurrency');
  const av = meta('product:availability') ?? meta('og:availability') ?? meta('availability');
  const a = av ? String(attr(av, 'content') ?? '') : '';
  return { price, currency: c ? attr(c, 'content') : null,
    availability: /out|sold|ناموجود/i.test(a) ? 'out_of_stock' : /in ?stock|instock|available|موجود/i.test(a) ? 'in_stock' : 'unknown', via: 'meta' };
}

/** Toman from the page's currency (IRR / ریال divided by 10); the connector's setting wins unless it is 'auto'. */
export function toToman(price, pageCurrency, configured = 'auto') {
  const cur = configured !== 'auto' ? configured : String(pageCurrency ?? 'IRT').toUpperCase();
  return /^(IRR|RIAL|ریال)$/.test(cur) ? Math.round(price / 10) : price;
}
