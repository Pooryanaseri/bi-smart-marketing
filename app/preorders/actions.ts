'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { jalaliToIso } from '@/lib/jalali.mjs';
import { createPreorder, notifyPreorder, setPreorderActive } from '@/modules/preorders';
import { parseAmount } from '@/modules/wallet';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

const UUID = /^[0-9a-f-]{36}$/;
async function owner() {
  const claims = await getSessionClaims('/preorders');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه پیش‌فروش را مدیریت می‌کند.');
  return claims;
}
const latin = (s: string) => s.replace(FA_DIGITS, latinDigit);

/** «۱۴۰۵/۰۸/۲۰» (Jalali) or 2026-11-10 -> ISO date */
function arrivalIso(raw: string): string {
  const s = latin(raw.trim());
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
  const m = s.match(/^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$/);
  if (m) return jalaliToIso(Number(m[1]), Number(m[2]), Number(m[3]));
  throw new Error('تاریخ رسیدن را مثل ۱۴۰۵/۰۸/۲۰ بنویسید.');
}

async function createAction_(formData: FormData) {
  const claims = await owner();
  const price = parseAmount(String(formData.get('price') ?? ''));
  const capRaw = String(formData.get('cap') ?? '').trim();
  const cap = capRaw ? parseAmount(capRaw) : null;
  if (!Number.isFinite(price) || (cap !== null && !Number.isInteger(cap))) throw new Error('قیمت و تعداد را با عدد بنویسید.');
  const category = String(formData.get('category') ?? '');
  const r = await withTenant(claims, (db) => createPreorder(db, {
    title: String(formData.get('title') ?? '').trim(), description: String(formData.get('description') ?? '').trim() || null, price,
    arrival: arrivalIso(String(formData.get('arrival') ?? '')), cap, category: UUID.test(category) ? category : null,
    key: `preorder:${String(formData.get('key') ?? '')}`,
  }));
  revalidatePath('/preorders');
  redirect(`/preorders?made=${r.code}#list-h`);
}

async function activeAction_(formData: FormData) {
  const claims = await owner();
  await withTenant(claims, (db) => setPreorderActive(db, String(formData.get('id') ?? ''), formData.get('active') === 'true'));
  revalidatePath('/preorders');
  redirect('/preorders#list-h');
}

async function notifyAction_(formData: FormData) {
  const claims = await owner();
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  const r = await withTenant(claims, (db) => notifyPreorder(db, String(formData.get('id') ?? ''), `${base}/p/${String(formData.get('code') ?? '')}`));
  revalidatePath('/');
  redirect(`/preorders?notified=${r.duplicate ? 'dup' : 'ok'}#list-h`);
}

export async function preorderCreateAction(formData: FormData) { return guarded(() => createAction_(formData)); }
export async function preorderActiveAction(formData: FormData) { return guarded(() => activeAction_(formData)); }
export async function preorderNotifyAction(formData: FormData) { return guarded(() => notifyAction_(formData)); }
