import { api, ApiError, str } from '@/lib/api';
import { decideCorrection } from '@/modules/uplift';

/** POST /api/v1/corrections/{id}/decide { approve: boolean, note? } — owner only (GR-07); a rejection needs a note. */
export const POST = api(async ({ db, params, body }) => {
  if (typeof body.approve !== 'boolean') throw new ApiError(422, 'invalid_request', 'approve باید true یا false باشد.');
  return { result: await decideCorrection(db, params.id, body.approve, str(body, 'note', { max: 500 })) };
}, { owner: true });
