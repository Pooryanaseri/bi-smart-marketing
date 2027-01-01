'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
export async function logSample(id:string,store:string,category:number,seconds:number,ok:boolean){
  const c=await getSessionClaims('/support');
  if(c?.seller_role!=='support'||c.seller_id!==store||!Number.isInteger(seconds)||seconds<1||seconds>86400)return false;
  await withTenant(c,db=>db.query('select app.coach_sample($1,$2,$3,$4)',[id,category,seconds,ok]));
  return true;
}
