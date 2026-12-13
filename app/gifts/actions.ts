'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { createPartnerLink, createStoryLink, recordPartnerPayout, setGiftLinkActive, setReceiptEnabled } from '@/modules/gifts';
import { parseAmount } from '@/modules/wallet';

async function owner() {
  const claims = await getSessionClaims('/gifts');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه این بخش را تغییر می‌دهد.');
  return claims;
}

async function receiptAction_(formData: FormData) {
  const claims = await owner();
  await withTenant(claims, (db) => setReceiptEnabled(db, formData.get('on') === 'on'));
  revalidatePath('/gifts');
  redirect('/gifts#receipt-h');
}

async function storyLinkAction_(formData: FormData) {
  const claims = await owner();
  const title = String(formData.get('title') ?? '').trim();
  const amount = parseAmount(String(formData.get('amount') ?? '').trim());
  const days = parseAmount(String(formData.get('days') ?? '').trim());
  if (!Number.isFinite(amount) || amount <= 0) throw new Error('مبلغ هدیه را به تومان وارد کنید.');
  if (!Number.isInteger(days) || days < 1 || days > 90) throw new Error('اعتبار هدیه باید ۱ تا ۹۰ روز باشد.');
  const channel = ['instagram', 'telegram', 'other'].includes(String(formData.get('channel'))) ? String(formData.get('channel')) : 'instagram';
  const r = await withTenant(claims, (db) => createStoryLink(db, title, amount, days, channel));
  revalidatePath('/gifts');
  redirect(r.created ? `/gifts?made=${r.code}#links-h` : `/gifts?refused=${r.gate.reason ?? 'gate'}&amount=${amount}#story-h`);
}

async function linkActiveAction_(formData: FormData) {
  const claims = await owner();
  const id = String(formData.get('id') ?? '');
  await withTenant(claims, (db) => setGiftLinkActive(db, id, formData.get('active') === 'true'));
  revalidatePath('/gifts');
  redirect('/gifts#links-h');
}

async function partnerAction_(formData: FormData) {
  const claims = await owner();
  const name = String(formData.get('name') ?? '').trim();
  const phone = String(formData.get('phone') ?? '').trim() || null;
  const pct = parseAmount(String(formData.get('pct') ?? '').trim());
  const amount = parseAmount(String(formData.get('amount') ?? '').trim());
  const days = parseAmount(String(formData.get('days') ?? '').trim());
  const cdays = parseAmount(String(formData.get('cdays') ?? '90').trim());
  if (![pct, amount, days, cdays].every(Number.isFinite)) throw new Error('عددها را درست وارد کنید.');
  const r = await withTenant(claims, (db) => createPartnerLink(db, name, phone, pct, amount, days, cdays));
  revalidatePath('/gifts');
  redirect(r.created ? `/gifts?made=${r.code}#partners-h` : `/gifts?refused=${r.gate.reason ?? 'gate'}&amount=${amount}#partners-h`);
}

async function payoutAction_(formData: FormData) {
  const claims = await owner();
  const amount = parseAmount(String(formData.get('amount') ?? '').trim());
  const key = String(formData.get('key') ?? '');
  if (!Number.isFinite(amount) || amount <= 0) throw new Error('مبلغ پرداخت را به تومان وارد کنید.');
  await withTenant(claims, (db) => recordPartnerPayout(db, String(formData.get('id') ?? ''), amount, String(formData.get('note') ?? '').trim() || null, `payout:${key}`));
  revalidatePath('/gifts');
  redirect('/gifts#partners-h');
}

export async function partnerAction(formData: FormData) { return guarded(() => partnerAction_(formData)); }
export async function payoutAction(formData: FormData) { return guarded(() => payoutAction_(formData)); }
export async function receiptAction(formData: FormData) { return guarded(() => receiptAction_(formData)); }
export async function storyLinkAction(formData: FormData) { return guarded(() => storyLinkAction_(formData)); }
export async function linkActiveAction(formData: FormData) { return guarded(() => linkActiveAction_(formData)); }
