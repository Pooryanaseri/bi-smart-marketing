/**
 * The Node.js half of instrumentation.ts's onRequestError (kept in its own file so the edge build never sees the
 * database client): one JSON line for the host's logs, then public.app_errors (migration 0195) — the route pattern,
 * the kind and the masked first line only (src/lib/app-errors.mjs); never the request body, the user or the store.
 * Recording never throws.
 */
import { errorRecord } from './app-errors.mjs';
import { withPublicActions } from './db';

export async function recordRequestError(err: unknown, request: { path?: string; method?: string }, context: { routeType?: string; routePath?: string }) {
  const r = errorRecord(err, request, context);
  console.error(JSON.stringify({ level: 'error', at: new Date().toISOString(), ...r }));
  try {
    await withPublicActions((db) => db.query('SELECT public.record_app_error($1, $2, $3, $4, $5)', [r.fingerprint, r.kind, r.route, r.message, r.digest]));
  } catch { /* the log line above is enough when the database is the problem */ }
}
