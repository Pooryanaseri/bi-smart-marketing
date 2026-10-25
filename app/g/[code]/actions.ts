'use server';

import { cookies, headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { cookieOptions } from '@/lib/auth';
import { claimGift, GIFT_COOKIE, GIFT_LINK, giftPage, requestGiftCode } from '@/lib/gift';
import { normalizePhone } from '@/lib/local-auth.mjs';

const latin = (s: string) => s.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));

export async function requestGiftCodeAction(formData: FormData) {
  const link = String(formData.get('link') ?? '');
  if (!GIFT_LINK.test(link)) redirect('/g/invalid');
  const phone = normalizePhone(String(formData.get('phone') ?? ''));
  if (!phone) redirect(`/g/${link}?error=phone`);
  const page = await giftPage(link);
  if (!page?.open) redirect(`/g/${link}`);
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
  const r = await requestGiftCode(link, phone, page.store, ip);
  if (r !== 'sent') redirect(`/g/${link}?error=${r}`);
  (await cookies()).set(GIFT_COOKIE, `${link}:${phone}`, cookieOptions(15 * 60));
  redirect(`/g/${link}?step=code`);
}

export async function claimGiftAction(formData: FormData) {
  const link = String(formData.get('link') ?? '');
  if (!GIFT_LINK.test(link)) redirect('/g/invalid');
  const jar = await cookies();
  const [cLink, phone] = (jar.get(GIFT_COOKIE)?.value ?? '').split(':');
  if (cLink !== link || !phone) redirect(`/g/${link}?error=expired`);
  const code = latin(String(formData.get('code') ?? '').trim());
  if (!/^\d{6}$/.test(code)) redirect(`/g/${link}?step=code&error=code`);
  const name = String(formData.get('name') ?? '').trim().slice(0, 80) || null;
  // consent is the visitor's own tick, never pre-checked (an unticked box sends nothing)
  const r = await claimGift(link, phone, code, name, formData.get('consent') === 'yes');
  if (r.status === 'wrong_code') redirect(`/g/${link}?step=code&error=code`);
  jar.delete(GIFT_COOKIE);
  redirect(`/g/${link}?state=${r.status}${r.consent_pending ? '&consent=pending' : ''}`);
}

export async function restartGiftAction(formData: FormData) {
  const link = String(formData.get('link') ?? '');
  (await cookies()).delete(GIFT_COOKIE);
  redirect(GIFT_LINK.test(link) ? `/g/${link}` : '/g/invalid');
}
