import { api, ApiError, num, str } from '@/lib/api';
import { getConnectors, setConnector, setConnectorConfig } from '@/modules/competitors';

/** GET /api/v1/competitors/connectors — connectors with adapter, config (no secrets), legal attestation and health. */
export const GET = api(async ({ db }) => ({ connectors: await getConnectors(db) }));

/**
 * POST /api/v1/competitors/connectors { source, adapter: http_json|fixture, config, refresh_hours?, enabled?, legal_attestation? }
 * — owner only. The config is validated in SQL (no secret can be stored; the key's env name goes in auth.secret_env).
 * A changed config turns the connector off; send enabled: true with a legal attestation to turn it on.
 */
export const POST = api(async ({ db, body }) => {
  const source = str(body, 'source', { required: true, max: 31 })!;
  const adapter = str(body, 'adapter', { max: 10 }) ?? 'http_json';
  if (!['fixture', 'http_json'].includes(adapter)) throw new ApiError(422, 'invalid_request', 'adapter یکی از http_json و fixture است.');
  const config = (body.config ?? {}) as Record<string, unknown>;
  if (typeof config !== 'object' || Array.isArray(config)) throw new ApiError(422, 'invalid_request', 'config باید شیء JSON باشد.');
  const configured = await setConnectorConfig(db, source, adapter as 'fixture' | 'http_json', config, num(body, 'refresh_hours', { min: 1, max: 168, integer: true }) ?? 24);
  const enabled = typeof body.enabled === 'boolean'
    ? await setConnector(db, source, body.enabled, str(body, 'legal_attestation', { max: 2000 }), num(body, 'rate_limit_per_minute', { min: 1, max: 60 }))
    : null;
  return { connector: configured, switch: enabled };
}, { owner: true });
