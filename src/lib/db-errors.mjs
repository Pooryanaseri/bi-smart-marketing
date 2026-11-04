// Why the app could not use its database, as a fixed key the page turns into advice (never the message itself, which
// may carry a host or a user name). Pure; tested in tests/db-errors.test.mjs.
export function dbErrorKind(e) {
  const m = String(e?.message ?? e ?? '');
  const code = String(e?.code ?? '');
  if (/RUNTIME_DATABASE_URL is not set/i.test(m)) return 'unset';
  if (/is privileged; log in as app_runtime/i.test(m)) return 'privileged';
  if (code === '28P01' || /password authentication failed/i.test(m)) return 'password';
  if (/tenant or user not found/i.test(m)) return 'pooler_user';
  if (/role "?app_runtime"? does not exist/i.test(m)) return 'role';
  if (/Invalid URL|URI malformed/i.test(m) || code === 'ERR_INVALID_URL') return 'url';
  if (/certificate|SSL|TLS/i.test(m)) return 'ssl';
  if (code === 'ENOTFOUND' || code === 'EAI_AGAIN' || /getaddrinfo/i.test(m)) return 'host';
  if (code === 'ECONNREFUSED' || code === 'ETIMEDOUT' || /timeout|timed out/i.test(m)) return 'unreachable';
  if (code === '42883' || code === '42P01' || /does not exist/i.test(m)) return 'schema';
  if (code === '53300' || /too many (clients|connections)|remaining connection slots/i.test(m)) return 'busy';
  return 'other';
}

/**
 * TLS for the database with the provider's own certificate authority (DB_SSL_CA: the PEM text, e.g. Supabase's
 * «Download certificate»), verified as usual. Without it, the connection string decides (node-postgres defaults).
 */
export function sslFromEnv(env = process.env) {
  const ca = env.DB_SSL_CA?.trim();
  return ca ? { ca: ca.replace(/\\n/g, '\n'), rejectUnauthorized: true } : undefined;
}

/**
 * The pool's connection: with DB_SSL_CA, TLS verified against that authority (the URL's own ssl parameters dropped,
 * since node-postgres lets them override an explicit ssl setting); without it, the connection string as given.
 */
export function pgConnection(connectionString, env = process.env) {
  const ssl = sslFromEnv(env);
  if (!ssl || !connectionString) return { connectionString };
  try {
    const u = new URL(connectionString);
    for (const k of ['sslmode', 'ssl', 'sslrootcert', 'sslcert', 'sslkey', 'uselibpqcompat']) u.searchParams.delete(k);
    return { connectionString: u.toString(), ssl };
  } catch {
    return { connectionString };
  }
}
