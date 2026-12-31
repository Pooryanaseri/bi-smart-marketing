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
 * @param {boolean} [singleOffer] Refuse ambiguous structured prices in automated checks.
 * @returns {{ price: number, currency: string | null, availability: 'in_stock' | 'out_of_stock' | 'unknown', via: 'json-ld' | 'meta' } | null}
 */
export function extractPagePrice(html, singleOffer = false) {
  let offer = null;
  let products = 0;
  for (const m of html.matchAll(/<script[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)) {
    let data;
    try { data = JSON.parse(m[1].trim()); } catch { continue; }
    for (const o of walk(data)) {
      const t = typeOf(o);
      if (singleOffer && ((t.includes('Product') && ++products > 1) ||
          t.some(x => ['ItemList','ProductGroup','AggregateOffer'].includes(x)) ||
          (Array.isArray(o.offers) && o.offers.length > 1))) return null;
      if (t.some((x) => /^(Offer|AggregateOffer)$/.test(x))) {
        const r = fromOffer(o);
        if (singleOffer && (offer || !r || o.lowPrice != null || o.highPrice != null)) return null;
        if (r) {
          offer = { ...r, via: 'json-ld' };
          if (!singleOffer) return offer;
        }
      }
    }
  }
  const metas = [...html.matchAll(/<meta\b[^>]*>/gi)].map((x) => x[0]);
  if (singleOffer) {
    const prices = new Set(), currencies = new Set();
    if (offer) {
      prices.add(offer.price);
      if (offer.currency) currencies.add(String(offer.currency).trim().toUpperCase());
    }
    for (const tag of metas) {
      const names = [attr(tag,'property'),attr(tag,'name'),attr(tag,'itemprop')];
      if (names.some(n=>['product:price:amount','og:price:amount','price'].includes(n)))
        prices.add(parsePrice(attr(tag,'content') ?? ''));
      if (names.some(n=>['product:price:currency','og:price:currency','priceCurrency'].includes(n)))
        currencies.add(String(attr(tag,'content') ?? '').trim().toUpperCase());
    }
    if (prices.size > 1 || currencies.size > 1) return null;
  }
  if (offer) return offer;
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
