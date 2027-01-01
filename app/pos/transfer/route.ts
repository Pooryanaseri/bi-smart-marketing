import { createHash } from 'node:crypto';
import { cookies } from 'next/headers';
import { sameOrigin } from '@/lib/api';
import { registerSession } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { listSellProducts } from '@/modules/quick-sale';

const uuid=/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers:{'Cache-Control':'private, no-store'}});
async function context() {
  const {claims}=await registerSession();
  const token=(await cookies()).get('kimia_pos')?.value;
  if (!claims || !token || !uuid.test(token)) return null;
  const station=await withTenant(claims,async db=>(await db.query("SELECT public.pos_station($1) s WHERE app.current_seller_role() IN ('owner','staff')",[token])).rows[0]?.s);
  if (!station) return null;
  const scope=createHash('sha256').update([claims.seller_id,claims.sub,token].join(':')).digest('hex');
  return {claims,token,scope,station};
}
export async function GET(request:Request) {
  const ctx=await context();
  if (!ctx) return reply({error:'ورود صندوق‌دار و اتصال دستگاه به شعبه لازم است.'},403);
  const term=new URL(request.url).searchParams.get('q');
  if (term!==null) {
    const customers=await withTenant(ctx.claims,async db=>(await db.query('SELECT * FROM public.pos_find_customers($1,$2)',[ctx.token,term.slice(0,80)])).rows);
    return reply({scope:ctx.scope,customers});
  }
  return reply({scope:ctx.scope,station:ctx.station,products:await withTenant(ctx.claims,listSellProducts)});
}
export async function POST(request:Request) {
  if (!sameOrigin(request) || !request.headers.get('content-type')?.startsWith('application/json')) return reply({},403);
  const ctx=await context();
  if (!ctx) return reply({error:'برای انتقال، دوباره با حساب صندوق‌دار وارد شوید.'},403);
  const p=await request.json().catch(()=>null);
  if (!p || p.scope!==ctx.scope) return reply({error:'این فروش متعلق به حساب یا دستگاه دیگری است.'},409);
  try {
    if (p.action==='alias' && uuid.test(p.customer) && typeof p.mobile==='string') {
      await withTenant(ctx.claims,db=>db.query('SELECT public.pos_add_phone($1,$2,$3)',[ctx.token,p.customer,p.mobile.slice(0,22)]));
      return reply({saved:true});
    }
    if(p.action==='inquiry'){
      if(!uuid.test(p.key)||typeof p.product!=='string'||p.product.trim().length<2||p.product.length>90||
        !['thinking','other','out_of_stock','too_expensive'].includes(p.reason))return reply({error:'درخواست معتبر نیست.'},422);
      if(typeof p.at!=='string'||!Number.isFinite(Date.parse(p.at))||(p.sms&&!p.phone))return reply({error:'زمان ثبت یا شماره همراه معتبر نیست.'},422);
      const entry={channel:'in_store',captured_at:new Date(p.at).toISOString(),phone:typeof p.phone==='string'?p.phone.slice(0,20):null,
        name:typeof p.name==='string'?p.name.trim().slice(0,80):null,sms_permission:p.sms===true,entry_key:p.key,product_text:p.product.trim(),outcome:p.reason,
        asked:p.reason==='out_of_stock'?'availability':p.reason==='too_expensive'?'price':'other',
        note:'ثبت آفلاین · تاریخ گزارش بر اساس زمان مراجعه'};
      const saved=await withTenant(ctx.claims,async db=>(await db.query('SELECT public.record_inquiry($1::jsonb) r',[entry])).rows[0].r);
      return reply({key:p.key,inquiry:saved.inquiry_id});
    }
    const items=p.items;
    if (!uuid.test(p.key) || !Array.isArray(items) || !items.length || items.length>50 ||
      items.some(i=>!i || !uuid.test(i.product_id) || !Number.isSafeInteger(i.quantity) || i.quantity<1 ||
        !Number.isSafeInteger(i.unit_price) || i.unit_price<0) || !Number.isSafeInteger(p.total) || p.total<=0 ||
      typeof p.at!=='string' || !Number.isFinite(Date.parse(p.at)) || typeof p.phone!=='string' || typeof p.name!=='string' ||
      !['pos','cash','bank','credit'].includes(p.pay)) return reply({error:'اطلاعات فاکتور ناقص است.'},422);
    const sale={items,idempotency_key:p.key,phone:p.phone.slice(0,22),name:p.name.trim().slice(0,80),captured_at:p.at,
      expected_total:p.total,channel:'',pay:p.pay,consent_sms:p.consent===true};
    const invoice=await withTenant(ctx.claims,async db=>(await db.query('SELECT public.pos_sale($1,$2) r',[ctx.token,JSON.stringify(sale)])).rows[0].r);
    return reply({key:p.key,invoice:invoice.invoice_id,number:invoice.order_number});
  } catch(e) {
    const msg=e instanceof Error?e.message:'';
    return reply({error:/^[\u0600-\u06ff]/.test(msg)?msg:'ثبت قطعی انجام نشد. وضعیت کالا، مشتری و دوره حسابداری را بررسی کنید.'},409);
  }
}
