import { api, str } from '@/lib/api';
import { decideReferral } from '@/modules/referral';

/** POST /api/v1/referrals/{id}/approve-reward { approve?: boolean, note? } — owner's manual review of a suspicious referral. */
export const POST = api(async ({ db, params, body }) => ({
  decision: await decideReferral(db, params.id, body.approve !== false, str(body, 'note', { max: 500 })),
}), { owner: true });
