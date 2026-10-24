// SMS provider adapters. Every adapter returns { ok, providerMessageId?, error? }
// and never throws for provider-side failures (the outbox decides on retries).
import { appendFileSync, mkdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import path from 'node:path';

/**
 * Sandbox: writes each message as one JSON line to a local file and reports
 * success. The provider id is derived from the idempotency key, so a resend
 * of the same message is recognisable. Used in development and CI.
 */
export function sandboxProvider({ file = '.outbox/sandbox.jsonl', failFor = () => false } = {}) {
  return {
    name: 'sandbox',
    async send({ to, text, idempotencyKey }) {
      if (failFor(to)) return { ok: false, error: 'sandbox: simulated provider failure' };
      mkdirSync(path.dirname(file), { recursive: true });
      appendFileSync(file, `${JSON.stringify({ to, text, idempotencyKey, at: new Date().toISOString() })}\n`);
      return { ok: true, providerMessageId: `sbx-${createHash('sha1').update(idempotencyKey).digest('hex').slice(0, 16)}` };
    },
  };
}

/**
 * Kavenegar (https://kavenegar.com/rest.html) — sms/send.json.
 * Only constructed when SMS_PROVIDER=kavenegar and an API key is configured.
 */
export function kavenegarProvider({ apiKey, sender, fetchImpl = fetch, baseUrl = 'https://api.kavenegar.com/v1' }) {
  if (!apiKey) throw new Error('KAVENEGAR_API_KEY is required for the kavenegar provider');
  return {
    name: 'kavenegar',
    async send({ to, text, idempotencyKey }) {
      const body = new URLSearchParams({ receptor: to, message: text, localid: idempotencyKey.slice(0, 64) });
      if (sender) body.set('sender', sender);
      try {
        const res = await fetchImpl(`${baseUrl}/${encodeURIComponent(apiKey)}/sms/send.json`, {
          method: 'POST',
          headers: { 'content-type': 'application/x-www-form-urlencoded' },
          body,
          signal: AbortSignal.timeout(15_000),
        });
        const json = await res.json().catch(() => null);
        const status = json?.return?.status;
        const id = json?.entries?.[0]?.messageid;
        if (res.ok && status === 200 && id !== undefined) return { ok: true, providerMessageId: String(id) };
        return { ok: false, error: `kavenegar: HTTP ${res.status}, status ${status ?? 'n/a'} ${json?.return?.message ?? ''}`.trim() };
      } catch (e) {
        return { ok: false, error: `kavenegar: ${e.message}` };
      }
    },
    /** The panel's remaining credit (account/info.json, in rial) in toman; never throws, never echoes the key. */
    async balance() {
      try {
        const res = await fetchImpl(`${baseUrl}/${encodeURIComponent(apiKey)}/account/info.json`, { signal: AbortSignal.timeout(15_000) });
        const json = await res.json().catch(() => null);
        const rial = Number(json?.entries?.remaincredit);
        if (res.ok && json?.return?.status === 200 && Number.isFinite(rial)) return { ok: true, creditToman: Math.floor(rial / 10) };
        return { ok: false, error: `kavenegar: HTTP ${res.status}, status ${json?.return?.status ?? 'n/a'}` };
      } catch (e) {
        return { ok: false, error: `kavenegar: ${e.name === 'TimeoutError' ? 'timeout' : 'unreachable'}` };
      }
    },
  };
}

const pick = (obj, dotted) => String(dotted).split('.').reduce((o, k) => (o == null ? undefined : o[k]), obj);

/**
 * Generic JSON-over-HTTPS provider, for any Iranian SMS panel with a JSON API,
 * configured only by env (no code change per panel):
 *   SMS_HTTP_URL            https endpoint (http only for localhost)
 *   SMS_HTTP_BODY_TEMPLATE  JSON with placeholders {to} {text} {id} {from}, e.g.
 *                           {"mobile":"{to}","message":"{text}","ref":"{id}","line":"{from}"}
 *   SMS_HTTP_AUTH_HEADER / SMS_HTTP_AUTH_VALUE   e.g. Authorization / "Bearer ..." (secret: env only)
 *   SMS_HTTP_ID_PATH        dotted path of the message id in the JSON reply (required)
 *   SMS_HTTP_OK_PATH / SMS_HTTP_OK_VALUE         optional extra success check
 *   SMS_HTTP_SENDER         sender line for {from}
 *   SMS_HTTP_BALANCE_URL / SMS_HTTP_BALANCE_PATH / SMS_HTTP_BALANCE_UNIT (rial | toman, default rial)
 *                           optional: GET (same auth header) and where the remaining credit is, for the low-credit warning
 * Errors never contain the auth value or the message text.
 */
export function httpProvider({ url, bodyTemplate, authHeader, authValue, idPath, okPath, okValue, sender = '', fetchImpl = fetch,
  balanceUrl, balancePath, balanceUnit = 'rial' }) {
  if (!url) throw new Error('SMS_HTTP_URL is required for the http provider');
  const u = new URL(url);
  if (u.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(u.hostname)) throw new Error('SMS_HTTP_URL must use https');
  if (!bodyTemplate) throw new Error('SMS_HTTP_BODY_TEMPLATE is required for the http provider');
  if (!idPath) throw new Error('SMS_HTTP_ID_PATH is required for the http provider');
  if (!bodyTemplate.includes('{to}') || !bodyTemplate.includes('{text}')) throw new Error('SMS_HTTP_BODY_TEMPLATE needs {to} and {text}');
  // placeholders are replaced by JSON-escaped strings, so a message cannot break the JSON
  const esc = (v) => JSON.stringify(String(v)).slice(1, -1);
  JSON.parse(bodyTemplate.replace(/\{(to|text|id|from)\}/g, 'x'));
  return {
    name: 'http',
    async send({ to, text, idempotencyKey }) {
      const values = { to, text, id: idempotencyKey.slice(0, 64), from: sender };
      const body = bodyTemplate.replace(/\{(to|text|id|from)\}/g, (_, k) => esc(values[k]));
      const headers = { 'content-type': 'application/json', accept: 'application/json' };
      if (authHeader && authValue) headers[authHeader] = authValue;
      try {
        // no redirects: the auth header must never reach another host or plain http
        const res = await fetchImpl(u.toString(), { method: 'POST', headers, body, redirect: 'error', signal: AbortSignal.timeout(15_000) });
        const json = await res.json().catch(() => null);
        const id = json ? pick(json, idPath) : undefined;
        const okField = okPath ? pick(json, okPath) : undefined;
        const okMatch = !okPath || String(okField) === String(okValue ?? 'true');
        if (res.ok && okMatch && id !== undefined && id !== null && id !== '') return { ok: true, providerMessageId: String(id) };
        return { ok: false, error: `http: HTTP ${res.status}${okPath ? `, ${okPath}=${String(okField ?? 'n/a').slice(0, 40)}` : ''}${id == null ? ', no message id' : ''}` };
      } catch (e) {
        return { ok: false, error: `http: ${e.name === 'TimeoutError' ? 'timeout' : e.message}` };
      }
    },
    // the remaining credit, only when the panel's balance endpoint is configured
    ...(balanceUrl && balancePath ? { async balance() {
      const b = new URL(balanceUrl);
      if (b.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(b.hostname)) return { ok: false, error: 'http: SMS_HTTP_BALANCE_URL must use https' };
      const headers = { accept: 'application/json' };
      if (authHeader && authValue) headers[authHeader] = authValue;
      try {
        const res = await fetchImpl(b.toString(), { headers, redirect: 'error', signal: AbortSignal.timeout(15_000) });
        const json = await res.json().catch(() => null);
        const v = Number(json ? pick(json, balancePath) : NaN);
        if (res.ok && Number.isFinite(v)) return { ok: true, creditToman: Math.floor(balanceUnit === 'toman' ? v : v / 10) };
        return { ok: false, error: `http: balance HTTP ${res.status}` };
      } catch (e) {
        return { ok: false, error: `http: balance ${e.name === 'TimeoutError' ? 'timeout' : 'unreachable'}` };
      }
    } } : {}),
  };
}

/**
 * purpose 'service' (0099): messages to the owner (daily digest, alerts) go from the service line when one is set
 * (SMS_SERVICE_SENDER): an advertising line is blocked for many numbers and needs the opt-out keyword.
 */
export function providerFromEnv(env = process.env, { purpose = 'marketing', fetchImpl = fetch } = {}) {
  const service = purpose === 'service' && env.SMS_SERVICE_SENDER ? env.SMS_SERVICE_SENDER : null;
  // in production a missing setting is an error: the sandbox would record real phones as "sent" (review 0058)
  if (env.NODE_ENV === 'production' && !env.SMS_PROVIDER) throw new Error('SMS_PROVIDER must be set in production (sandbox, kavenegar or http)');
  const name = env.SMS_PROVIDER ?? 'sandbox';
  if (name === 'sandbox') return sandboxProvider({ file: env.SANDBOX_OUTBOX_FILE });
  if (name === 'kavenegar') return kavenegarProvider({ apiKey: env.KAVENEGAR_API_KEY, sender: service ?? env.KAVENEGAR_SENDER, fetchImpl });
  if (name === 'http') {
    return httpProvider({ url: env.SMS_HTTP_URL, bodyTemplate: env.SMS_HTTP_BODY_TEMPLATE, authHeader: env.SMS_HTTP_AUTH_HEADER,
      authValue: env.SMS_HTTP_AUTH_VALUE, idPath: env.SMS_HTTP_ID_PATH, okPath: env.SMS_HTTP_OK_PATH, okValue: env.SMS_HTTP_OK_VALUE,
      sender: service ?? env.SMS_HTTP_SENDER, fetchImpl,
      balanceUrl: env.SMS_HTTP_BALANCE_URL, balancePath: env.SMS_HTTP_BALANCE_PATH, balanceUnit: env.SMS_HTTP_BALANCE_UNIT === 'toman' ? 'toman' : 'rial' });
  }
  throw new Error(`unknown SMS_PROVIDER: ${name}`);
}
