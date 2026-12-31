import 'server-only';
import { createHash, randomUUID } from 'node:crypto';
import type { PoolClient } from 'pg';
import { type NextRequest, NextResponse } from 'next/server';
import { apiAllowed } from './support-policy';
import { liveAccess, SESSION_COOKIE, type TenantClaims, verifySessionToken } from './auth';
import { withTenant } from './db';
import { analyticsAsOf } from './as-of';

/**
 * REST API v1 (PDF §20). Every handler runs inside withTenant: the verified JWT
 * claims are installed and the queries run as `authenticated`, so RLS and the
 * SQL functions' own role checks decide what a caller may see and do (GR-03).
 *
 * - Auth: `Authorization: Bearer <access token>`, or the session cookie. A
 *   cookie-authenticated write must come from the same origin (CSRF).
 * - Writes need `Idempotency-Key` (GR-04): a retry with the same key and body
 *   returns the stored response; another body with that key gets 422.
 * - Errors: { error: { code, message } } with the HTTP status mapped from the
 *   SQLSTATE; internal errors never leak details (a request id is logged).
 * - Rate limit: RATE_LIMIT_PER_MIN per user and instance (default 300).
 */

export class ApiError extends Error {
  constructor(public status: number, public code: string, message: string) { super(message); }
}

type Params = Record<string, string>;
export interface ApiContext {
  req: NextRequest;
  db: PoolClient;
  claims: TenantClaims;
  params: Params;
  /** Parsed JSON body (writes only). */
  body: Record<string, unknown>;
}
interface Options { owner?: boolean }
type Handler = (ctx: ApiContext) => Promise<unknown>;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const KEY_RE = /^[A-Za-z0-9._:-]{8,200}$/;
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

const ISO_TS_RE = /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

/** A real calendar date (2026-02-30 is not). */
export const isDate = (v: string) => DATE_RE.test(v) && new Date(`${v}T00:00:00Z`).toISOString().slice(0, 10) === v;

// [status, code, generic message]. The message of an error the database code raises on purpose (RAISE)
// is meant for the caller; a native Postgres message (constraint, column, type names) never leaves.
const SQLSTATE: Record<string, [number, string, string]> = {
  '42501': [403, 'forbidden', 'اجازه این کار را ندارید.'],
  P0002: [404, 'not_found', 'یافت نشد.'],
  '22023': [422, 'invalid_request', 'ورودی نامعتبر است.'],
  '22P02': [422, 'invalid_request', 'ورودی نامعتبر است.'],
  '22007': [422, 'invalid_request', 'تاریخ یا زمان نامعتبر است.'],
  '22008': [422, 'invalid_request', 'تاریخ یا زمان نامعتبر است.'],
  '22003': [422, 'invalid_request', 'عدد خارج از بازه مجاز است.'],
  '23514': [422, 'rule_violated', 'این مقدار با قواعد مجاز سازگار نیست.'],
  '23502': [422, 'invalid_request', 'یک مقدار لازم خالی است.'],
  '23503': [422, 'invalid_reference', 'به رکوردی ارجاع شده که وجود ندارد.'],
  '23505': [409, 'conflict', 'این رکورد قبلاً ثبت شده است.'],
  '55000': [409, 'invalid_state', 'این کار در وضعیت فعلی ممکن نیست.'],
  '40001': [409, 'retry', 'تداخل هم‌زمانی؛ دوباره تلاش کنید.'],
  '40P01': [409, 'retry', 'تداخل هم‌زمانی؛ دوباره تلاش کنید.'],
};

const buckets = new Map<string, { n: number; reset: number }>();
function rateLimited(sub: string): number | null {
  const limit = Number(process.env.RATE_LIMIT_PER_MIN ?? 300);
  const now = Date.now();
  const b = buckets.get(sub);
  if (!b || b.reset <= now) { buckets.set(sub, { n: 1, reset: now + 60_000 }); return null; }
  b.n += 1;
  return b.n > limit ? Math.ceil((b.reset - now) / 1000) : null;
}

async function authenticate(req: NextRequest): Promise<{ claims: TenantClaims; viaCookie: boolean }> {
  const bearer = req.headers.get('authorization')?.match(/^Bearer\s+(.+)$/i)?.[1];
  const token = bearer ?? req.cookies.get(SESSION_COOKIE)?.value;
  const claims = token ? await verifySessionToken(token) : null;
  if (!claims?.seller_id) throw new ApiError(401, 'unauthenticated', 'ورود لازم است.');
  const access=await liveAccess(claims);
  if (!apiAllowed(access.blocked,req.nextUrl.pathname)) throw new ApiError(403,'blocked','مالک این دسترسی را بسته است.');
  if (access.restricted) throw new ApiError(403, 'pos_only', 'این حساب فقط برای ثبت فروش است.');
  if (access.role==='staff' && !/^\/api\/v1\/(?:customers(?:\/[\da-f-]{36}(?:\/(?:consent|archive-marketing))?)?|wallet\/debit|assistant\/chat|loyalty\/tiers)\/?$/i.test(req.nextUrl.pathname))
    throw new ApiError(403,'forbidden','دسترسی کارمند محدود به فروش و پیگیری مشتریان است.');
  return { claims:{...claims,seller_role:access.role}, viaCookie: !bearer };
}

export function sameOrigin(req: Request): boolean {
  const origin = req.headers.get('origin');
  if (!origin) return false;
  try { return new URL(origin).host === (req.headers.get('x-forwarded-host') ?? req.headers.get('host')); } catch { return false; }
}

const json = (status: number, body: unknown, headers?: Record<string, string>) => NextResponse.json(body, { status, headers });

function toResponse(e: unknown, requestId: string): NextResponse {
  if (e instanceof ApiError) return json(e.status, { error: { code: e.code, message: e.message } });
  const { code, routine } = (e ?? {}) as { code?: string; routine?: string };
  if (code && SQLSTATE[code]) {
    const [status, name, generic] = SQLSTATE[code];
    const raised = routine === 'exec_stmt_raise';
    if (!raised) console.warn(`[api ${requestId}] ${code}: ${(e as Error).message}`);
    return json(status, { error: { code: name, message: raised ? (e as Error).message : generic } });
  }
  console.error(`[api ${requestId}]`, (e as Error)?.message ?? e);
  return json(500, { error: { code: 'internal', message: 'خطای داخلی', request_id: requestId } });
}

/** Wraps a route handler: auth, rate limit, tenant transaction, idempotency, error mapping. */
export function api(handler: Handler, opts: Options = {}) {
  return async (req: NextRequest, ctx: { params: Promise<Params> }) => {
    const requestId = randomUUID();
    try {
      const { claims, viaCookie } = await authenticate(req);
      const retry = rateLimited(claims.sub);
      if (retry) return json(429, { error: { code: 'rate_limited', message: 'تعداد درخواست‌ها زیاد است.' } }, { 'Retry-After': String(retry) });
      if (opts.owner && claims.seller_role !== 'owner') throw new ApiError(403, 'forbidden', 'فقط مالک فروشگاه.');
      const params = (await ctx.params) ?? {};
      for (const [k, v] of Object.entries(params)) {
        if (k.endsWith('id') && !UUID_RE.test(v)) throw new ApiError(404, 'not_found', 'یافت نشد.');
      }
      const write = req.method !== 'GET' && req.method !== 'HEAD';
      if (!write) {
        const data = await withTenant(claims, (db) => handler({ req, db, claims, params, body: {} }));
        return json(200, { data });
      }

      if (viaCookie && !sameOrigin(req)) throw new ApiError(403, 'cross_origin', 'درخواست از مبدأ دیگر پذیرفته نیست.');
      const key = req.headers.get('idempotency-key') ?? '';
      if (!KEY_RE.test(key)) throw new ApiError(400, 'idempotency_key_required', 'سرآیند Idempotency-Key (۸ تا ۲۰۰ نویسه) لازم است.');
      const raw = await req.text();
      let body: Record<string, unknown> = {};
      if (raw.trim()) {
        try { body = JSON.parse(raw); } catch { throw new ApiError(400, 'invalid_json', 'بدنه JSON معتبر نیست.'); }
        if (typeof body !== 'object' || body === null || Array.isArray(body)) throw new ApiError(400, 'invalid_json', 'بدنه باید یک شیء JSON باشد.');
      }
      const path = new URL(req.url).pathname;
      const hash = createHash('sha256').update(`${req.method} ${path}\n${raw}`).digest('hex');

      const out = await withTenant(claims, async (db) => {
        // claim the key first: a concurrent retry waits on this row and then sees the stored answer
        const ins = await db.query(
          `INSERT INTO public.api_idempotency_keys (idempotency_key, method, path, request_hash, actor)
           VALUES ($1, $2, $3, $4, $5) ON CONFLICT (seller_id, idempotency_key) DO NOTHING RETURNING id`,
          [key, req.method, path, hash, claims.sub]);
        if (ins.rowCount === 0) {
          const prev = (await db.query('SELECT request_hash, status, response FROM public.api_idempotency_keys WHERE idempotency_key = $1', [key])).rows[0];
          if (!prev || prev.request_hash !== hash) throw new ApiError(422, 'idempotency_key_reused', 'این Idempotency-Key برای درخواست دیگری به کار رفته است.');
          return { status: prev.status as number, body: prev.response, replayed: true };
        }
        const data = await handler({ req, db, claims, params, body });
        const status = (data as { __status?: number })?.__status ?? 200;
        const payload = { data: stripStatus(data) };
        await db.query('UPDATE public.api_idempotency_keys SET status = $2, response = $3 WHERE id = $1', [ins.rows[0].id, status, payload]);
        return { status, body: payload, replayed: false };
      });
      return json(out.status, out.body, out.replayed ? { 'Idempotent-Replayed': 'true' } : undefined);
    } catch (e) {
      return toResponse(e, requestId);
    }
  };
}

/**
 * A read-only POST that may wait on something slow outside the database (the assistant's model): auth, rate limit
 * (perMin per user), same-origin for a cookie, a JSON body; no transaction is held for the whole request — the handler
 * opens a short one per read with run(). Nothing is written, so no Idempotency-Key is needed.
 */
export function apiQuery(handler: (ctx: { req: NextRequest; claims: TenantClaims; body: Record<string, unknown>;
  run: <T>(fn: (db: PoolClient) => Promise<T>) => Promise<T> }) => Promise<unknown>, { perMin = 10 }: { perMin?: number } = {}) {
  const local = new Map<string, { n: number; reset: number }>();
  return async (req: NextRequest) => {
    const requestId = randomUUID();
    try {
      const { claims, viaCookie } = await authenticate(req);
      const now = Date.now(), b = local.get(claims.sub);
      if (!b || b.reset <= now) local.set(claims.sub, { n: 1, reset: now + 60_000 });
      else if (++b.n > perMin) return json(429, { error: { code: 'rate_limited', message: 'تعداد درخواست‌ها زیاد است.' } }, { 'Retry-After': String(Math.ceil((b.reset - now) / 1000)) });
      if (viaCookie && !sameOrigin(req)) throw new ApiError(403, 'cross_origin', 'درخواست از مبدأ دیگر پذیرفته نیست.');
      const raw = await req.text();
      if (raw.length > 20_000) throw new ApiError(413, 'too_large', 'درخواست بیش از حد بزرگ است.');
      let body: Record<string, unknown> = {};
      try { body = raw.trim() ? JSON.parse(raw) : {}; } catch { throw new ApiError(400, 'invalid_json', 'بدنه JSON معتبر نیست.'); }
      if (typeof body !== 'object' || body === null || Array.isArray(body)) throw new ApiError(400, 'invalid_json', 'بدنه باید یک شیء JSON باشد.');
      const data = await handler({ req, claims, body, run: (fn) => withTenant(claims, fn) });
      return json(200, { data });
    } catch (e) {
      return toResponse(e, requestId);
    }
  };
}

function stripStatus(d: unknown): unknown {
  if (d && typeof d === 'object' && '__status' in d) { const rest = { ...(d as Record<string, unknown>) }; delete rest.__status; return rest; }
  return d;
}

/** A handler result with a non-200 status (e.g. 201 Created, 202 Accepted). */
export const withStatus = <T extends object>(status: number, data: T) => ({ __status: status, ...data });

// ---- input helpers -----------------------------------------------------------

export function asOfParam(req: NextRequest): string {
  const v = req.nextUrl.searchParams.get('as_of');
  if (v === null) return analyticsAsOf();
  if (!isDate(v)) throw new ApiError(422, 'invalid_request', 'as_of باید تاریخ معتبر YYYY-MM-DD باشد.');
  return v;
}

export function page(req: NextRequest): { limit: number; offset: number } {
  const limit = Number(req.nextUrl.searchParams.get('limit') ?? 50);
  const offset = Number(req.nextUrl.searchParams.get('offset') ?? 0);
  if (!Number.isInteger(limit) || limit < 1 || limit > 200 || !Number.isInteger(offset) || offset < 0) {
    throw new ApiError(422, 'invalid_request', 'limit بین ۱ و ۲۰۰ و offset نامنفی است.');
  }
  return { limit, offset };
}

export function uuidParam(req: NextRequest, name: string, required = true): string | null {
  const v = req.nextUrl.searchParams.get(name);
  if (v === null && !required) return null;
  if (!v || !UUID_RE.test(v)) throw new ApiError(422, 'invalid_request', `${name} باید شناسه معتبر باشد.`);
  return v;
}

export function str(body: Record<string, unknown>, name: string, opts: { required?: boolean; max?: number } = {}): string | null {
  const v = body[name];
  if (v === undefined || v === null || v === '') {
    if (opts.required) throw new ApiError(422, 'invalid_request', `${name} لازم است.`);
    return null;
  }
  if (typeof v !== 'string' || v.length > (opts.max ?? 2000)) throw new ApiError(422, 'invalid_request', `${name} باید متن باشد.`);
  return v;
}

/** An ISO date or timestamp that the database will accept (Date.parse alone accepts "2026"). */
export function timestamp(body: Record<string, unknown>, name: string): string | null {
  const v = str(body, name, { max: 40 });
  if (v === null) return null;
  const day = v.slice(0, 10);
  if (!ISO_TS_RE.test(v) || !isDate(day) || Number.isNaN(Date.parse(v.length === 10 ? `${v}T00:00:00Z` : v))) {
    throw new ApiError(422, 'invalid_request', `${name} باید تاریخ/زمان ISO معتبر باشد.`);
  }
  return v;
}

export function num(body: Record<string, unknown>, name: string, opts: { required?: boolean; min?: number; max?: number; integer?: boolean } = {}): number | null {
  const v = body[name];
  if (v === undefined || v === null) {
    if (opts.required) throw new ApiError(422, 'invalid_request', `${name} لازم است.`);
    return null;
  }
  if (typeof v !== 'number' || !Number.isFinite(v) || (opts.integer && !Number.isInteger(v))
      || (opts.min !== undefined && v < opts.min) || (opts.max !== undefined && v > opts.max)) {
    throw new ApiError(422, 'invalid_request', `${name} باید عدد در بازه مجاز باشد.`);
  }
  return v;
}

export function uuidBody(body: Record<string, unknown>, name: string, required = true): string | null {
  const v = body[name];
  if ((v === undefined || v === null) && !required) return null;
  if (typeof v !== 'string' || !UUID_RE.test(v)) throw new ApiError(422, 'invalid_request', `${name} باید شناسه معتبر باشد.`);
  return v;
}

/** 404 when a row is not visible to the caller (RLS hides other sellers' rows the same way). */
export function found<T>(row: T | undefined | null, what = 'یافت نشد.'): T {
  if (row === undefined || row === null) throw new ApiError(404, 'not_found', what);
  return row;
}
