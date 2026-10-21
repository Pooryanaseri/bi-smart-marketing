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

// WooCommerce order status -> import status; null = not final yet (wait for the next update)
const WOO_STATUS = { completed: 'completed', cancelled: 'cancelled', failed: 'cancelled', refunded: 'returned' };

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
  const status = WOO_STATUS[String(o.status ?? '').toLowerCase()];
  if (!status) return { skip: `status_${String(o.status ?? 'unknown').toLowerCase()}` };
  const b = o.billing ?? {};
  const phone = normalizeMobile(b.phone);
  const code = Number(o.customer_id) > 0 ? `WC-${Number(o.customer_id)}` : phone ? `WC-P${phone}` : null;
  const customer = code ? {
    code, first_name: str(b.first_name), last_name: str(b.last_name), phone, email: str(b.email), city: str(b.city), region: str(b.state),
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
    purchased_at: str(o.date_paid_gmt) ? `${o.date_paid_gmt}Z`.replace(/ZZ$/, 'Z') : str(o.date_created_gmt) ? `${o.date_created_gmt}Z`.replace(/ZZ$/, 'Z') : str(o.date_created),
    shipping_cost: num(o.shipping_total) ?? 0,
    tax_amount: num(o.total_tax) ?? 0,
    discount_amount: 0,
    total_amount: num(o.total),
    currency: str(o.currency),
    items,
  };
  return { customer, invoice };
}

/**
 * Generic connector: { customers?: [...], invoices?: [...] } already in the
 * import row format (docs/integrations.md). Consent fields are dropped.
 */
export function mapGeneric(p) {
  if (!p || typeof p !== 'object') return { skip: 'not_an_object' };
  const strip = ({ marketing_consent, consent_sms, consent_email, ...rest }) => rest;
  const customers = Array.isArray(p.customers) ? p.customers.filter((c) => c && typeof c === 'object').map(strip) : [];
  const invoices = Array.isArray(p.invoices) ? p.invoices.filter((r) => r && typeof r === 'object') : [];
  if (!customers.length && !invoices.length) return { skip: 'empty' };
  return { customers, invoices };
}

/** kind + payload -> { skip } | { customers: rows, invoices: rows } */
export function mapShopEvent(kind, payload) {
  if (kind === 'woocommerce') {
    const m = mapWooOrder(payload);
    if (m.skip) return m;
    return { customers: m.customer ? [m.customer] : [], invoices: [m.invoice] };
  }
  if (kind === 'generic') return mapGeneric(payload);
  return { skip: `unknown_kind_${kind}` };
}
