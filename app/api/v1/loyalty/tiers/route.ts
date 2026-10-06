import { api } from '@/lib/api';
import { getTiers } from '@/modules/loyalty';

/** GET /api/v1/loyalty/tiers — thresholds and benefits of each tier. */
export const GET = api(async ({ db }) => ({ tiers: await getTiers(db) }));
