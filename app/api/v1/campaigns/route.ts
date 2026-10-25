import { api, ApiError, num, str, withStatus } from '@/lib/api';

const OBJECTIVES = new Set(['winback', 'retention', 'cross_sell', 'clearance', 'onboarding', 'replenishment', 'cart_recovery', 'inquiry_conversion', 'new_arrivals']);

// Messages go by SMS only: no email sender exists, so an email campaign would fail at send time.
const smsOnly = (channel: string | null) => {
  if (channel !== null && channel !== 'sms') throw new ApiError(422, 'invalid_request', 'فقط کانال پیامک (sms) پشتیبانی می‌شود.');
  return channel;
};

/**
 * POST /api/v1/campaigns — create a draft campaign (PDF §13 fields). It is sent only
 * after POST /campaigns/{id}/launch, which runs the gates (consent, GR-06, risk, GR-07).
 */
export const POST = api(async ({ db, body }) => {
  const objective = str(body, 'objective', { required: true })!;
  if (!OBJECTIVES.has(objective)) throw new ApiError(422, 'invalid_request', 'objective نامعتبر است.');
  const segments = body.segments ?? [];
  if (!Array.isArray(segments) || segments.some((x) => typeof x !== 'string')) throw new ApiError(422, 'invalid_request', 'segments باید آرایه متن باشد.');
  const obj = (k: string) => {
    const v = body[k] ?? {};
    if (typeof v !== 'object' || Array.isArray(v)) throw new ApiError(422, 'invalid_request', `${k} باید شیء باشد.`);
    return v;
  };
  const { rows } = await db.query(
    `INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, exclusion_rules, message, tone, channel,
       incentive_type, incentive_discount_pct, expected_uplift_pct, budget, control_group_pct, attribution_window_days, success_kpi, message_b)
     VALUES ($1, $2, jsonb_build_object('segments', $3::jsonb), $4, $5, $6, coalesce($7, 'friendly'), coalesce($8, 'sms'),
       coalesce($9, 'none'), coalesce($10, 0), coalesce($11, 0), $12, coalesce($13, 10), coalesce($14, 7), coalesce($15, 'net_profit'), $16)
     RETURNING id, status`,
    [str(body, 'name', { required: true, max: 200 }), objective, JSON.stringify(segments), obj('inclusion_rules'), obj('exclusion_rules'),
     str(body, 'message', { required: true, max: 1000 }), str(body, 'tone'), smsOnly(str(body, 'channel')),
     str(body, 'incentive_type'), num(body, 'incentive_discount_pct', { min: 0, max: 100 }), num(body, 'expected_uplift_pct', { min: 0, max: 100 }),
     num(body, 'budget', { min: 0 }), num(body, 'control_group_pct', { min: 5, max: 50, integer: true }), num(body, 'attribution_window_days', { min: 1, max: 90, integer: true }),
     str(body, 'success_kpi'),
     // optional second text for an A/B test of the wording (migration 0082); checked like `message` at launch
     str(body, 'message_b', { max: 1000 })]);
  return withStatus(201, { campaign: rows[0] });
});
