import type { PoolClient } from 'pg';
export function termReview(
  db: PoolClient,
): Promise<
  Array<{
    a: Date;
    b: Date;
    ended: boolean;
    meetings: string;
    trackable:string; identified:string; timed:string; contacts:string; same_item:string; measured:string; delta:string|null; mature: string; converted: string; trend: {month:string; sales:number}[];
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
    items: { source?:string|null; issue: string; state: string; action: string; person: string; end?:string; result?: string }[] | null;
  }>
>;
