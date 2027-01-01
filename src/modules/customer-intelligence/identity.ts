import type {PoolClient} from 'pg';
export type Pair={a:string;b:string;first:string;second:string;stamp:string;reverse:string;pending:number;total:number;phone:boolean;email:boolean;decision:string};
export async function pairs(db:PoolClient,page=1){
 return (await db.query<Pair>(`
 WITH people AS MATERIALIZED (
 SELECT id,code,first_name,last_name,updated_at,nullif(phone_norm,'') phone,nullif(lower(trim(email)),'') mail
 FROM public.customers WHERE seller_id=app.current_seller_id() AND erased_at IS NULL
 ), old AS (SELECT primary_id a,other_id b,decision FROM app.customer_matches WHERE seller_id=app.current_seller_id() AND decision<>'undo'),
 candidates AS (
 SELECT a.id a,b.id b FROM people a JOIN people b ON a.phone=b.phone AND a.id<b.id
 UNION SELECT a.id,b.id FROM people a JOIN people b ON a.mail=b.mail AND a.id<b.id
 ), relevant AS (
 SELECT c.a,c.b,'pending' decision FROM candidates c WHERE NOT EXISTS(
 SELECT FROM old m WHERE (m.a=c.a AND m.b=c.b) OR (m.a=c.b AND m.b=c.a) OR (m.decision='same' AND m.b IN(c.a,c.b)))
 UNION ALL SELECT * FROM old
 )
 SELECT r.*,count(*) OVER()::int total,(count(*) FILTER(WHERE decision='pending') OVER())::int pending,concat_ws(' ',x.code,x.first_name,x.last_name) AS "first",concat_ws(' ',y.code,y.first_name,y.last_name) AS "second",
 x.phone=y.phone phone,x.mail=y.mail email,
 md5(x.updated_at::text||'/'||y.updated_at::text) stamp,md5(y.updated_at::text||'/'||x.updated_at::text) reverse
 FROM relevant r JOIN people x ON x.id=r.a JOIN people y ON y.id=r.b
 ORDER BY (r.decision='pending') DESC,r.a,r.b LIMIT 10 OFFSET $1`,[(page-1)*10])).rows;
}
