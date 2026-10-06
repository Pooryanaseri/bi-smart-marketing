import { api } from '@/lib/api';
import { listModels, listRuns } from '@/modules/ml';

/** GET /api/v1/models — the model registry (champion first) and the latest train / score / evaluate runs. */
export const GET = api(async ({ db }) => ({ models: await listModels(db), runs: await listRuns(db) }));
