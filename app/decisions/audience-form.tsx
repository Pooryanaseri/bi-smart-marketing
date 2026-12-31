import {getSessionClaims} from '@/lib/auth';
import {withTenant} from '@/lib/db';
import {businessToday} from '@/lib/as-of';
import {claimsFor} from '@/modules/support';
import {context,people} from '@/modules/support/reviews';
import {eligible,type Person} from '@/modules/support/audience';
import Form from './form';

const compact=({id,code,contact}:Person)=>({id,code,contact});
export default function AudienceForm({pool,store,...props}:Omit<React.ComponentProps<typeof Form>,'lookup'|'sample'> & {pool:Person[];store:string}){
  const {group,ids}=props.b;
  const chosen=new Set(ids);
  const members=['custom','prospect'].includes(group)?[]:eligible(pool,group,'observe',['mixed','credit'].includes(props.p.model));
  const contacts=members.filter(x=>x.contact);
  const sample={total:members.length,reachable:contacts.length,normal:members.slice(0,100).map(compact),
    contact:contacts.slice(0,100).map(compact),initial:members.filter(m=>chosen.has(m.id)).map(compact)};
  async function lookup(term:string,contact:boolean){
    'use server';
    const c=await getSessionClaims('/decisions');
    if(!c || (c.seller_role!=='support' && !(c.seller_role==='owner'&&c.seller_id===store))
      ||typeof term!=='string'||!term.trim()||term.length>60) return [];
    return withTenant(c.seller_role==='support'?claimsFor(c,store):c,async db=>{
      const ctx=await context(db);
      if(!ctx)return [];
      const rows=await people(db,businessToday(),term);
      return eligible(rows,group,contact?'contact':'observe',['mixed','credit'].includes(ctx.profile.model)).slice(0,100).map(compact);
    });
  }
  return <Form {...props} sample={sample} lookup={lookup}/>;
}
