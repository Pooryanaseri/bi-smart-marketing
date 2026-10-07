import { api } from '@/lib/api';
import { disableCrawler } from '@/modules/competitors';

/** POST /api/v1/competitors/crawler/disable — kill switch (PDF §20): every external connector of the seller off, queued checks skipped. */
export const POST = api(async ({ db }) => ({ result: await disableCrawler(db) }));
