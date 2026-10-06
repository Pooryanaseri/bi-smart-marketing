import { api, ApiError, found, withStatus } from '@/lib/api';

/**
 * POST /api/v1/suggestions/{id}/execute — suggestions are executed by the job
 * (`job:execute-suggestions`) through the campaign gates, never directly from a
 * request. An approved suggestion is accepted for the next run (202); anything
 * else is refused with its current state.
 */
export const POST = api(async ({ db, params }) => {
  const s = found((await db.query('SELECT id, status, campaign_id FROM public.smart_suggestions WHERE id = $1', [params.id])).rows[0]);
  if (s.status === 'approved' || s.status === 'scheduled' || s.status === 'executed') {
    return withStatus(s.status === 'approved' ? 202 : 200, {
      suggestion: s, execution: s.status === 'approved' ? 'queued for the next job:execute-suggestions run' : s.status,
    });
  }
  throw new ApiError(409, 'invalid_state', `پیشنهاد در وضعیت ${s.status} اجرا نمی‌شود (ابتدا باید تأیید شود).`);
});
