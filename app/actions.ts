'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { decideCampaign, dispatchCampaign } from '@/modules/action-engine';
import { eraseCustomer, setChannelConsent } from '@/modules/customer-intelligence';
import { decideSuggestion } from '@/modules/suggestions';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Human approval / rejection of a pending campaign (GR-07). The database re-checks the owner role. */
export async function decideCampaignAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند کمپین را تأیید یا رد کند.');
  const campaignId = String(formData.get('campaignId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(campaignId) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد کمپین دلیل لازم است.');
  await withTenant(claims, (db) => decideCampaign(db, campaignId, decision === 'approve', note));
  revalidatePath('/');
}

/** Owner starts an approved campaign: queues messages for the treatment group. */
export async function dispatchCampaignAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند ارسال را آغاز کند.');
  const campaignId = String(formData.get('campaignId') ?? '');
  if (!UUID_RE.test(campaignId)) throw new Error('درخواست نامعتبر');
  const reason = await withTenant(claims, (db) => dispatchCampaign(db, campaignId));
  revalidatePath('/');
  redirect(`/?notice=${reason ?? 'queued'}`);
}

/** Owner erases a customer's personal data (irreversible). The database re-checks owner + reason. */
export async function eraseCustomerAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند داده مشتری را حذف کند.');
  const customerId = String(formData.get('customerId') ?? '');
  const reason = String(formData.get('reason') ?? '').trim();
  if (!UUID_RE.test(customerId)) throw new Error('درخواست نامعتبر');
  if (reason.length < 5) throw new Error('برای حذف داده مشتری دلیل لازم است (دست‌کم ۵ نویسه).');
  const status = await withTenant(claims, (db) => eraseCustomer(db, customerId, reason));
  revalidatePath('/');
  redirect(`/?notice=${status}`);
}

/** Withdraw (any member) or grant with evidence (owner) one channel's consent. SQL re-checks both rules. */
export async function setChannelConsentAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims) throw new Error('ابتدا وارد شوید.');
  const customerId = String(formData.get('customerId') ?? '');
  const channel = String(formData.get('channel') ?? '');
  const granted = String(formData.get('granted') ?? '') === 'true';
  const evidence = String(formData.get('evidence') ?? '').trim() || null;
  if (!UUID_RE.test(customerId) || (channel !== 'sms' && channel !== 'email')) throw new Error('درخواست نامعتبر');
  if (granted && claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند رضایت را ثبت کند.');
  if (granted && (evidence ?? '').length < 5) throw new Error('برای ثبت رضایت، مرجع مدرک لازم است (دست‌کم ۵ نویسه).');
  await withTenant(claims, (db) => setChannelConsent(db, customerId, channel, granted, evidence));
  revalidatePath(`/customers/${customerId}`);
  revalidatePath('/');
  redirect(`/customers/${customerId}`);
}

/** Owner approves or rejects a pending smart suggestion (GR-07). The database re-checks owner + reason. */
export async function decideSuggestionAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند درباره پیشنهاد تصمیم بگیرد.');
  const id = String(formData.get('suggestionId') ?? '');
  const decision = String(formData.get('decision') ?? '');
  const note = String(formData.get('note') ?? '').trim() || null;
  if (!UUID_RE.test(id) || (decision !== 'approve' && decision !== 'reject')) throw new Error('درخواست نامعتبر');
  if (decision === 'reject' && !note) throw new Error('برای رد پیشنهاد دلیل لازم است.');
  await withTenant(claims, (db) => decideSuggestion(db, id, decision === 'approve', note));
  revalidatePath('/');
}
