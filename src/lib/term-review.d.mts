import type { PoolClient } from 'pg';
export function termReview(
  db: PoolClient,
): Promise<
  Array<{
    a: Date;
    b: Date;
    ended: boolean;
    meetings: string;
    requests: string;
    tasks: string;
    minutes: string;
    orders: string;
    revenue: string;
    profit: string | null;
    programs: string;
    finished: string;
    waiting: string;
    costs: string | null;
    items: { issue: string; state: string; action: string; person: string; result?: string }[] | null;
  }>
>;
