// Server errors kept in one place (migration 0195), from Next.js onRequestError (instrumentation.ts): what is kept is
// the route pattern (never the path with its codes or ids), the kind, and the error's first line with numbers, email
// addresses and phone numbers masked; grouped by a fingerprint of those. Pure (tests/app-errors.test.mjs).
import { createHash } from 'node:crypto';

const KIND = { render: 'page', action: 'action', route: 'route' };

/** The error's first line, without anything that could name a person or a record. */
export function maskMessage(message) {
  return String(message ?? '').split('\n')[0]
    .replace(/[\w.+-]+@[\w-]+\.[\w.-]+/g, '<email>')
    .replace(/(\+98|0)?9\d{9}\b/g, '<phone>')
    .replace(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi, '<id>')
    .replace(/\d{3,}/g, '#')
    .slice(0, 300);
}

/** What onRequestError keeps of one error. */
export function errorRecord(err, request, context) {
  const kind = KIND[context?.routeType] ?? 'other';
  const route = String(context?.routePath ?? '(unknown)').slice(0, 200);   // the pattern (/customers/[id]), not the path
  const message = maskMessage(err?.message ?? err);
  const digest = typeof err?.digest === 'string' ? err.digest.slice(0, 64) : null;
  const fingerprint = createHash('sha256').update(`${kind}|${route}|${message}`).digest('hex').slice(0, 32);
  return { fingerprint, kind, route, message, digest, method: String(request?.method ?? '').slice(0, 10) };
}

/** The ops alert's line for the last hour's errors (health-check), or null. */
export function errorsAlertLine(r) {
  if (!r || !(Number(r.errors) > 0)) return null;
  const top = (r.top ?? []).map((t) => `${t.route}: ${t.message} (${t.count})`).join('; ');
  return `server errors in the last hour: ${r.errors} (${r.kinds} kinds)${top ? ` — ${top}` : ''}`;
}
