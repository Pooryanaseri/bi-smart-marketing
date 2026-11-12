/**
 * Server errors in one place (migration 0195): every error of a request is printed as one JSON line (for the host's
 * logs) and kept in public.app_errors grouped by its fingerprint — the route pattern, the kind and the masked first
 * line only (src/lib/app-errors.mjs); never the request body, the user or the store. Recording never throws.
 */
export async function onRequestError(err: unknown, request: { path?: string; method?: string }, context: { routeType?: string; routePath?: string }) {
  if (process.env.NEXT_RUNTIME !== 'nodejs') return;
  const { errorRecord } = await import('./src/lib/app-errors.mjs');
  const r = errorRecord(err, request, context);
  console.error(JSON.stringify({ level: 'error', at: new Date().toISOString(), ...r }));
  try {
    const { withPublicActions } = await import('./src/lib/db');
    await withPublicActions((db) => db.query('SELECT public.record_app_error($1, $2, $3, $4, $5)', [r.fingerprint, r.kind, r.route, r.message, r.digest]));
  } catch { /* the log line above is enough when the database is the problem */ }
}
