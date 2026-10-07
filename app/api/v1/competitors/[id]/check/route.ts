import { api } from '@/lib/api';
import { requestCheck } from '@/modules/competitors';

/** POST /api/v1/competitors/{id}/check — queue an automatic check (PDF §20); refused while the connector is off. Idempotency-Key is the check key. */
export const POST = api(async ({ req, db, params }) => ({ check: await requestCheck(db, params.id, `api:${req.headers.get('idempotency-key')}`) }));
