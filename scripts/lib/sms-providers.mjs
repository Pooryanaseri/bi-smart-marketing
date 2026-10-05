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
  };
}

export function providerFromEnv(env = process.env) {
  const name = env.SMS_PROVIDER ?? 'sandbox';
  if (name === 'sandbox') return sandboxProvider({ file: env.SANDBOX_OUTBOX_FILE });
  if (name === 'kavenegar') return kavenegarProvider({ apiKey: env.KAVENEGAR_API_KEY, sender: env.KAVENEGAR_SENDER });
  throw new Error(`unknown SMS_PROVIDER: ${name}`);
}
