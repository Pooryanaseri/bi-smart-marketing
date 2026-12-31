'use server';
import { evidence } from './evidence';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';

export async function journeyAction(form: FormData) {
  const claims = await getSessionClaims('/service-review');
  if (claims?.seller_role !== 'owner') redirect('/');
  const step = String(form.get('step'));
  const path = String(form.get('path'));
  await withTenant(claims, async db => {
    if (step === 'start' && ['history','partial','new'].includes(path)) {
      await db.query(`INSERT INTO public.service_journeys(seller_id,path) VALUES (app.current_seller_id(),$1)
        ON CONFLICT (seller_id) DO UPDATE SET path=EXCLUDED.path WHERE service_journeys.delivered_at IS NULL`,[path]);
      return;
    }
    if (step!=='received' && step!=='acted') return;
    const current=(await db.query('select path from public.service_journeys where seller_id=app.current_seller_id() for update')).rows[0];
    if (!current || current.path!==path) return;
    const available=await evidence(db);
    if (available[path as keyof typeof available]!==true) return;
    if (step === 'received') {
      await db.query('UPDATE public.service_journeys SET delivered_at=now() WHERE seller_id=app.current_seller_id() AND delivered_at IS NULL');
    } else if (step === 'acted') {
      await db.query('UPDATE public.service_journeys SET acted_at=now() WHERE seller_id=app.current_seller_id() AND delivered_at IS NOT NULL AND acted_at IS NULL');
    }
  });
  redirect('/service-review');
}
