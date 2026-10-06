import { api, found, withStatus } from '@/lib/api';

/**
 * POST /api/v1/campaigns/{id}/launch — owner only. A draft goes through the gates
 * (submit_campaign); an approved campaign is dispatched (kill switch, quiet hours and
 * frequency cap apply). One that needs approval stays pending (202).
 */
export const POST = api(async ({ db, params }) => {
  const c = found((await db.query('SELECT id, status FROM public.campaigns WHERE id = $1', [params.id])).rows[0]);
  let submit = null;
  let status = c.status as string;
  if (status === 'draft') {
    submit = (await db.query('SELECT public.submit_campaign($1) AS r', [c.id])).rows[0].r;
    status = submit.accepted ? submit.status : 'draft';
    if (!submit.accepted) return withStatus(422, { launched: false, submit });
  }
  if (status === 'pending_approval') return withStatus(202, { launched: false, waiting_for: 'owner_approval', submit });
  const dispatch = (await db.query('SELECT public.dispatch_campaign($1) AS r', [c.id])).rows[0].r;
  return { launched: Boolean(dispatch.dispatched), submit, dispatch };
}, { owner: true });
