import { api, uuidBody } from '@/lib/api';
import { inviteReferral } from '@/modules/referral';

/** POST /api/v1/referrals/invite { customer_id } — owner-approved invitation; eligibility (PDF §9) enforced in SQL. */
export const POST = api(async ({ db, body }) => ({ invitation: await inviteReferral(db, uuidBody(body, 'customer_id')!, null) }), { owner: true });
