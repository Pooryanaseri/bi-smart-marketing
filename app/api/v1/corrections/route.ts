import { api } from '@/lib/api';
import { getCorrections } from '@/modules/uplift';

/** GET /api/v1/corrections — self-correction proposals and decisions (PDF §15). */
export const GET = api(async ({ db }) => ({ corrections: await getCorrections(db) }));
