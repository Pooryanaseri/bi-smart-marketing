import type { PoolClient } from 'pg';
export type SharedCase = {
  id: string;
  due: string;
  linked: string;
  focus: string;
  finished: string | null;
  complete: boolean | null;
  next: string | null;
  contacted: string | null;
  drill: string | null;
  drillDue: string | null;
  assigned: string | null;
  assessment: string | null;
  agent: string | null;
  policy: string | null;
  reconsider: string | null;
  conclusion: string | null;
  verified?: boolean | null;
  eligible?: string[] | null;
  signal?: 'above' | 'loss' | 'uncertain' | null;
  net: number | null;
};
export async function cases(db: PoolClient, mode: 'agent' | 'owner' | 'team'): Promise<SharedCase[] | null> {
  if (!(await db.query("select to_regprocedure('public.coach_cases(text)') is not null ready")).rows[0].ready)
    return null;
  return (await db.query('select public.coach_cases($1) items', [mode])).rows[0].items;
}
