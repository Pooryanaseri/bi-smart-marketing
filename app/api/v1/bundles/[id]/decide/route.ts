import { api, ApiError, str } from '@/lib/api';
import { decideBundle } from '@/modules/recommender/bundles';

/** POST /api/v1/bundles/{id}/decide { decision: approve|reject|retire, note? } — owner only (GR-07); reject and retire need a note. */
export const POST = api(async ({ db, params, body }) => {
  const decision = str(body, 'decision', { required: true, max: 10 });
  if (!['approve', 'reject', 'retire'].includes(decision!)) throw new ApiError(422, 'invalid_request', 'decision یکی از approve، reject، retire است.');
  return { result: await decideBundle(db, params.id, decision as 'approve' | 'reject' | 'retire', str(body, 'note', { max: 500 })) };
}, { owner: true });
