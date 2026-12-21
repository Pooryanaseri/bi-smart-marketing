'use server';

import { cookies } from 'next/headers';
import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { cookieOptions, getSessionClaims, REFRESH_COOKIE, REFRESH_MAX_AGE_S, SESSION_COOKIE } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { toLatinDigits } from '@/lib/digits.mjs';
import { authProvider } from '@/lib/local-auth.mjs';
import { refreshLocal } from '@/lib/local-session';
import { visitChange } from '@/modules/monitor/visits';
import { permitted } from '@/lib/support-policy';
import { claimsFor, mySupportStores, supportTaskDone, switchStore } from '@/modules/support';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** «انجام شد»: a task of one of the supporter's stores, with minutes and a note (0187). */
async function taskDoneAction_(formData: FormData) {
  const claims = await getSessionClaims('/support');
  if (!claims || claims.seller_role !== 'support') throw new Error('این بخش مخصوص پشتیبان است.');
  const seller = String(formData.get('seller') ?? '');
  const key = String(formData.get('key') ?? '');
  const period = String(formData.get('period') ?? '');
  const raw = toLatinDigits(String(formData.get('minutes') ?? '')).trim();
  const minutes = raw === '' ? null : Number(raw);
  const note = String(formData.get('note') ?? '').trim();
  if (!UUID.test(seller) || !/^[a-z_]{2,40}$/.test(key) || !/^\d{4}-\d{2}-\d{2}$/.test(period)) throw new Error('درخواست نامعتبر');
  if (minutes !== null && !(Number.isInteger(minutes) && minutes >= 0 && minutes <= 600)) throw new Error('دقیقه را با عدد (۰ تا ۶۰۰) بنویسید.');
  if (note.length > 500) throw new Error('یادداشت حداکثر ۵۰۰ نویسه باشد.');
  await withTenant(claimsFor(claims, seller), (db) => supportTaskDone(db, key, period, minutes, note));
  revalidatePath('/support');
  redirect(`/support?done=1#s-${seller}`);
}

/** «ورود به این فروشگاه»: the supporter's default store changes and the session is renewed for it. */
async function switchStoreAction_(formData: FormData) {
  const claims = await getSessionClaims('/support');
  if (claims?.seller_role !== 'support') redirect('/');
  const seller = String(formData.get('seller') ?? '');
  if (!UUID.test(seller)) throw new Error('درخواست نامعتبر');
  if (authProvider() !== 'local') throw new Error('عوض کردن فروشگاه فقط با ورود داخلی آپ ممکن است.');
  await withTenant(claims, async db => {
    if (!(await mySupportStores(db)).some(s=>s.seller_id===seller)) throw new Error('این فروشگاه به شما تخصیص نیافته است.');
    await switchStore(db,seller);
    if (claims.session_family) await visitChange(db,'enter',seller);
  });
  const blocked:string[]=await withTenant(claimsFor(claims,seller),async db=>(await db.query("SELECT support_blocks FROM public.seller_members WHERE seller_id=$1 AND user_id=$2 AND role='support' AND status='active'",[seller,claims.sub])).rows[0]?.support_blocks??[]);
  const jar = await cookies();
  const refresh = jar.get(REFRESH_COOKIE)?.value;
  const s = refresh ? await refreshLocal(refresh).catch(() => null) : null;
  if (!s || s === 'busy') throw new Error('نشست تازه ساخته نشد؛ یک بار خارج و دوباره وارد شوید.');
  jar.set(SESSION_COOKIE, s.accessToken, cookieOptions(s.expiresIn));
  jar.set(REFRESH_COOKIE, s.refreshToken, cookieOptions(REFRESH_MAX_AGE_S));
  const requested=String(formData.get('destination')??'/');
  const valid=['/','/goal','/report','/support','/customers','/products','/status'];
  const target=valid.includes(requested)&&permitted(blocked,requested)?requested:valid.find(p=>permitted(blocked,p))??'/support';
  revalidatePath('/', 'layout');
  redirect(target);
}

export async function taskDoneAction(formData: FormData) { return guarded(() => taskDoneAction_(formData)); }
export async function switchStoreAction(formData: FormData) { return guarded(() => switchStoreAction_(formData)); }

export async function activateSubscriptionAction(form: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/support');
    const seller = String(form.get('seller') ?? '');
    const payment = String(form.get('payment') ?? '');
    if (claims?.seller_role !== 'support' || !UUID.test(seller) || !UUID.test(payment)) throw new Error('درخواست فعال‌سازی نامعتبر است.');
    await withTenant(claimsFor(claims, seller), db => db.query('SELECT public.support_activate_subscription($1)', [payment]));
    revalidatePath('/', 'layout');
    redirect('/support?done=1#s-' + seller);
  });
}

/** Record the next follow-up or close it with an outcome. SQL independently checks live membership and owner veto. */
export async function followupAction(form: FormData) {
  return guarded(async()=>{
    const claims=await getSessionClaims('/support');
    const seller=String(form.get('seller')??''), op=String(form.get('op')??''), id=String(form.get('id')??'');
    const due=String(form.get('due')??''), note=String(form.get('note')??'').trim();
    if (claims?.seller_role!=='support'||!UUID.test(seller)||!['add','complete'].includes(op)||note.length<3||note.length>500||
      (op==='add'&&!/^\d{4}-\d{2}-\d{2}$/.test(due))||(op==='complete'&&!UUID.test(id))) throw new Error('درخواست پیگیری نامعتبر است.');
    await withTenant(claimsFor(claims,seller),db=>db.query('SELECT public.support_followup_change($1,$2::date,$3,$4::uuid)',[op,op==='add'?due:null,note,op==='complete'?id:null]));
    revalidatePath('/support');revalidatePath('/oversight');
    redirect('/support?done=1#s-'+seller);
  });
}

/** Explicit return closes the recorded store context, not the underlying login. */
export async function returnSupportDeskAction() {
  return guarded(async()=>{
    const claims=await getSessionClaims('/support');
    if (claims?.seller_role==='support' && claims.session_family)
      await withTenant(claims,db=>visitChange(db,'return'));
    redirect('/support');
  });
}
