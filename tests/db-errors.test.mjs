// Why the app could not use its database (src/lib/db-errors.mjs): a fixed key per cause, and TLS with the provider's CA.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { dbErrorKind, pgConnection } from '../src/lib/db-errors.mjs';

test('each common cause gets its own key; nothing else leaks', () => {
  const k = (message, code) => dbErrorKind(Object.assign(new Error(message), code ? { code } : {}));
  assert.equal(k('RUNTIME_DATABASE_URL is not set'), 'unset');
  assert.equal(k('runtime database login "postgres" is privileged; log in as app_runtime (RUNTIME_DATABASE_URL)'), 'privileged');
  assert.equal(k('password authentication failed for user "app_runtime"', '28P01'), 'password');
  assert.equal(k('Tenant or user not found', 'XX000'), 'pooler_user');
  assert.equal(k('role "app_runtime" does not exist'), 'role');
  assert.equal(k('Invalid URL', 'ERR_INVALID_URL'), 'url');
  assert.equal(k('self-signed certificate in certificate chain', 'SELF_SIGNED_CERT_IN_CHAIN'), 'ssl');
  assert.equal(k('getaddrinfo ENOTFOUND db.example', 'ENOTFOUND'), 'host');
  assert.equal(k('connect ECONNREFUSED 127.0.0.1:5432', 'ECONNREFUSED'), 'unreachable');
  assert.equal(k('function public.demo_login_claims(uuid) does not exist', '42883'), 'schema');
  assert.equal(k('sorry, too many clients already', '53300'), 'busy');
  assert.equal(k('something new'), 'other');
});

test('with DB_SSL_CA: verified TLS against it, the URL\'s own ssl parameters dropped; without it: unchanged', () => {
  const url = 'postgresql://app_runtime.ref:pw@aws-0.pooler.supabase.com:5432/postgres?sslmode=require&application_name=x';
  assert.deepEqual(pgConnection(url, {}), { connectionString: url });
  const c = pgConnection(url, { DB_SSL_CA: '-----BEGIN CERTIFICATE-----\\nAAA\\n-----END CERTIFICATE-----' });
  assert.equal(c.ssl.rejectUnauthorized, true);
  assert.match(c.ssl.ca, /^-----BEGIN CERTIFICATE-----\nAAA\n/);
  assert.ok(!/sslmode/.test(c.connectionString) && /application_name=x/.test(c.connectionString));
});
