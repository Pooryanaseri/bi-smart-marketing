import { api, found } from '@/lib/api';

/** POST /api/v1/customers/{id}/archive-marketing — leave all marketing at once (one-way, PDF §19). */
export const POST = api(async ({ db, params }) => {
  await db.query("SELECT set_config('app.consent_source', 'staff', true), set_config('app.consent_evidence', 'api: archive-marketing', true)");
  const r = found((await db.query(
    'UPDATE public.customers SET archived_for_marketing = true WHERE id = $1 RETURNING id, archived_for_marketing', [params.id])).rows[0]);
  // queued messages of the customer are not sent: the dispatcher and the outbox re-check archived_for_marketing
  return { customer: r };
});
