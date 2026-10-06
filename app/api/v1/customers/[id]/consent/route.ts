import { api, ApiError, str } from '@/lib/api';

/**
 * POST /api/v1/customers/{id}/consent  { channel: 'sms'|'email', granted: boolean, evidence? }
 * Withdrawing: any member. Granting: owner with a written evidence reference (enforced in SQL).
 */
export const POST = api(async ({ db, params, body }) => {
  const channel = str(body, 'channel', { required: true });
  if (typeof body.granted !== 'boolean') throw new ApiError(422, 'invalid_request', 'granted باید true یا false باشد.');
  const { rows } = await db.query('SELECT public.set_channel_consent($1, $2, $3, $4) AS r',
    [params.id, channel, body.granted, str(body, 'evidence', { max: 500 })]);
  return { consent: rows[0].r };
});
