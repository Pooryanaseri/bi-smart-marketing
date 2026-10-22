// Shop order payloads -> import rows (the same rows a CSV import produces, so
// every check of import_batch applies: statuses, unknown SKUs, amounts, dates).
// Pure functions; no consent is ever set here (consent needs its own evidence),
// so a new customer from the shop starts without marketing consent.

const DIGITS = { '۰': '0', '۱': '1', '۲': '2', '۳': '3', '۴': '4', '۵': '5', '۶': '6', '۷': '7', '۸': '8', '۹': '9',
  '٠': '0', '١': '1', '٢': '2', '٣': '3', '٤': '4', '٥': '5', '٦': '6', '٧': '7', '٨': '8', '٩': '9' };
const num = (v) => {
  const n = Number(String(v ?? '').replace(/[۰-۹٠-٩]/g, (d) => DIGITS[d]).replace(/,/g, ''));
  return Number.isFinite(n) ? n : null;
};
const str = (v) => (typeof v === 'string' && v.trim() ? v.trim() : null);
// WooCommerce *_gmt fields have no zone suffix
const gmt = (v) => (str(v) ? `${str(v).replace(/Z$/i, '')}Z` : null);
const orderKey = (v) => String(v ?? '').trim().toUpperCase().slice(0, 100);

// WooCommerce order status -> import status; null = not final yet (wait for the next update)
const WOO_STATUS = { completed: 'completed', cancelled: 'cancelled', failed: 'cancelled', refunded: 'returned' };
// an order the customer started and did not pay: an abandoned checkout (migration 0086)
const WOO_UNPAID = new Set(['pending', 'failed']);
// WooCommerce payment_method -> 'cod' (the courier collects) | 'online' (a gateway) | null (unknown: bank transfer, cheque, none)
const WOO_OFFLINE = new Set(['bacs', 'cheque']);
const wooPayment = (v) => {
  const m = String(v ?? '').trim().toLowerCase();
  if (m === 'cod') return 'cod';
  return m && !WOO_OFFLINE.has(m) ? 'online' : null;
};

// WooCommerce order attribution (8.5+): order meta _wc_order_attribution_* -> first-touch fields of the customer row
const hostOf = (v) => {
  try { return str(v) ? new URL(str(v)).hostname.replace(/^www\./, '') : null; } catch { return null; }
};
function wooAttribution(o) {
  const meta = Object.fromEntries((Array.isArray(o.meta_data) ? o.meta_data : [])
    .filter((m) => m && typeof m.key === 'string' && m.key.startsWith('_wc_order_attribution_')).map((m) => [m.key.slice(22), m.value]));
  const out = {
    acquisition_source: str(meta.utm_source) ?? hostOf(meta.referrer),
    acquisition_medium: str(meta.utm_medium) ?? str(meta.source_type),
    acquisition_campaign: str(meta.utm_campaign),
  };
  return Object.fromEntries(Object.entries(out).filter(([, v]) => v !== null));
}

/** Iranian mobile -> 09xxxxxxxxx, else null. */
export function normalizeMobile(v) {
  const d = String(v ?? '').replace(/[۰-۹٠-٩]/g, (c) => DIGITS[c]).replace(/\D/g, '');
  const m = d.match(/^(?:0098|98|0)?(9\d{9})$/);
  return m ? `0${m[1]}` : null;
}

/**
 * One WooCommerce order (REST v3 / webhook "order.created|updated") ->
 * { skip?: reason } or { customer: row|null, invoice: row }.
 */
export function mapWooOrder(o) {
  if (!o || typeof o !== 'object' || o.id === undefined) return { skip: 'not_an_order' };
  const raw = String(o.status ?? '').toLowerCase();
  const status = WOO_STATUS[raw];
  if (!status && !WOO_UNPAID.has(raw)) return { skip: `status_${raw || 'unknown'}` };
  const b = o.billing ?? {};
  const phone = normalizeMobile(b.phone);
  const code = Number(o.customer_id) > 0 ? `WC-${Number(o.customer_id)}` : phone ? `WC-P${phone}` : null;
  const customer = code ? {
    code, first_name: str(b.first_name), last_name: str(b.last_name), phone, email: str(b.email), city: str(b.city), region: str(b.state),
    ...wooAttribution(o),
  } : null;
  const items = (Array.isArray(o.line_items) ? o.line_items : []).map((li) => {
    const qty = num(li.quantity);
    const sub = num(li.subtotal);
    const total = num(li.total);
    return {
      sku: str(li.sku) ?? (li.product_id ? `WC-${li.product_id}` : null),
      quantity: qty,
      unit_price: qty > 0 && sub !== null ? sub / qty : null,
      discount_amount: sub !== null && total !== null ? Math.max(0, Math.round((sub - total) * 100) / 100) : 0,
    };
  });
  const invoice = {
    order_number: `WC-${o.number ?? o.id}`,
    customer_code: code,
    status,
    purchased_at: gmt(o.date_paid_gmt) ?? gmt(o.date_created_gmt) ?? str(o.date_created),
    shipping_cost: num(o.shipping_total) ?? 0,
    tax_amount: num(o.total_tax) ?? 0,
    discount_amount: 0,
    total_amount: num(o.total),
    currency: str(o.currency),
    payment_method: wooPayment(o.payment_method),
    items,
  };
  // unpaid: only the customer link, the items and the amount; matched to a customer the store knows, never a new one
  const checkout = WOO_UNPAID.has(raw) ? {
    checkout_id: invoice.order_number, customer_code: code, phone, started_at: gmt(o.date_created_gmt) ?? str(o.date_created),
    total_amount: invoice.total_amount, payment_failed: raw === 'failed',
    items: items.map(({ sku, quantity, unit_price }) => ({ sku, quantity, unit_price })),
  } : null;
  if (!status) return { checkout };                       // pending: no invoice yet, wait for the next update
  // the shop's own modification time orders the deliveries: an older one never overwrites a newer one
  const version = { order_key: orderKey(invoice.order_number), modified_at: gmt(o.date_modified_gmt) ?? gmt(o.date_created_gmt) };
  return { customer, invoice, version, checkout };
}

const CONSENT = ['marketing_consent', 'consent_sms', 'consent_email'];
const NO = new Set(['false', '0', 'no', 'n', 'خیر', 'نه']);
/** A shop may pass on an opt-out (false), never a consent: anything but an explicit "no" is dropped. */
function keepOptOutsOnly(row) {
  const out = { ...row };
  for (const k of CONSENT) {
    if (!(k in out)) continue;
    if (out[k] === false || NO.has(String(out[k]).trim().toLowerCase())) out[k] = false;
    else delete out[k];
  }
  return out;
}

/**
 * Generic connector: { sent_at, customers?: [...], invoices?: [...] } already in the
 * import row format (docs/integrations.md). Consent: only opt-outs are kept.
 * Each invoice's version is its updated_at, else the body's sent_at.
 */
export function mapGeneric(p) {
  if (!p || typeof p !== 'object') return { skip: 'not_an_object' };
  const customers = Array.isArray(p.customers) ? p.customers.filter((c) => c && typeof c === 'object').map(keepOptOutsOnly) : [];
  const invoices = Array.isArray(p.invoices) ? p.invoices.filter((r) => r && typeof r === 'object') : [];
  const checkouts = Array.isArray(p.checkouts) ? p.checkouts.filter((r) => r && typeof r === 'object').slice(0, 500) : [];
  if (!customers.length && !invoices.length && !checkouts.length) return { skip: 'empty' };
  const versions = invoices.map((r) => ({ order_key: orderKey(r.order_number), modified_at: str(r.updated_at) ?? str(p.sent_at) }));
  return { customers, invoices, versions, checkouts };
}

/** kind + payload -> { skip } | { customers: rows, invoices: rows, versions: [{ order_key, modified_at }], checkouts: rows } */
export function mapShopEvent(kind, payload) {
  if (kind === 'woocommerce') {
    const m = mapWooOrder(payload);
    if (m.skip) return m;
    return { customers: m.customer && m.invoice ? [m.customer] : [], invoices: m.invoice ? [m.invoice] : [],
      versions: m.version ? [m.version] : [], checkouts: m.checkout ? [m.checkout] : [] };
  }
  if (kind === 'generic') return mapGeneric(payload);
  return { skip: `unknown_kind_${kind}` };
}
