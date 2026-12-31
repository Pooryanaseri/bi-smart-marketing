import {rank,type Factors} from './economic.ts';
import {businessToday} from '../../lib/as-of.ts';
import type { PoolClient } from 'pg';

export async function hasVotes(db: PoolClient): Promise<boolean> {
  return (await db.query("select to_regclass('public.finding_votes') is not null ok")).rows[0].ok;
}
export async function lockCase(db: PoolClient) {
  await db.query(
    "select pg_advisory_xact_lock(hashtextextended('reviews:'||app.current_seller_id()::text,0))",
  );
}
export async function approvedIssues(db: PoolClient) {
  if (!(await hasVotes(db))) return [];
  const day=businessToday();
  return (
    await db.query<{
      id: string;
      revision: number;
      title: string;
      topic: string;
      reason: string;
      source: string;
      metric: string;
      probe: string;
      evidence: string; related?:string[]; factors:Factors;
    }>(`
 SELECT f.id,f.revision,body->'related' related,
 jsonb_build_object('due',body->'due','impact',body->'impact','expense',body->'expense','effort',body->'effort','delay',body->'delay','confidence',body->'confidence','severity',body->'severity','urgency',body->'urgency') factors,body->>'title' title,body->>'topic' topic,body->>'reason' reason,
 case when body ? 'signal' then 'داده‌های کسب‌وکار' when origin='support' then 'مربی' else 'مالک' end as source,
 body->>'metric' metric, body->>'probe' probe,case when body ? 'signal' then body->>'example' end evidence
 FROM public.business_findings f JOIN public.finding_votes v ON v.seller_id=f.seller_id AND v.finding_id=f.id AND v.revision=f.revision
 WHERE f.seller_id=app.current_seller_id() AND f.shared AND v.accepted AND f.body=v.snapshot AND f.body->>'stage' IN ('open','doing')
 ORDER BY body->>'urgency' DESC,body->>'severity' DESC,saved DESC`)
  ).rows.sort((a,b)=>rank(b.factors,day)-rank(a.factors,day));
}
