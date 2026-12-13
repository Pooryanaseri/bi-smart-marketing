'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { createPrinterAgent, ignoreReceipt, recordMatchingReceipts, recordReceipt, revokePrinterAgent } from '@/modules/printer';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const idOf = (fd: FormData) => { const id = String(fd.get('id') ?? ''); if (!UUID_RE.test(id)) throw new Error('درخواست نامعتبر'); return id; };

async function signedIn() { const c = await getSessionClaims('/sell'); if (!c) redirect('/'); return c; }

async function record_(fd: FormData) {
  const claims = await signedIn();
  const n = await withTenant(claims, (db) => recordReceipt(db, idOf(fd), claims.sub));
  revalidatePath('/sell/printer');
  redirect(`/sell/printer?ok=${encodeURIComponent(n)}`);
}
async function recordMatching_() {
  const claims = await signedIn();
  const r = await withTenant(claims, (db) => recordMatchingReceipts(db, claims.sub));
  revalidatePath('/sell/printer');
  redirect(`/sell/printer?all=${r.recorded}&failed=${r.failed}`);
}
async function ignore_(fd: FormData) {
  const claims = await signedIn();
  await withTenant(claims, (db) => ignoreReceipt(db, idOf(fd), claims.sub));
  revalidatePath('/sell/printer');
  redirect('/sell/printer');
}
async function revoke_(fd: FormData) {
  const claims = await signedIn();
  if (claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه اتصال چاپگر را قطع می‌کند.');
  await withTenant(claims, (db) => revokePrinterAgent(db, idOf(fd)));
  revalidatePath('/sell/printer');
  redirect('/sell/printer#agents-h');
}

export async function recordPrintedAction(fd: FormData) { return guarded(() => record_(fd)); }
export async function recordMatchingPrintedAction() { return guarded(() => recordMatching_()); }
export async function ignorePrintedAction(fd: FormData) { return guarded(() => ignore_(fd)); }
export async function revokePrinterAgentAction(fd: FormData) { return guarded(() => revoke_(fd)); }

/** Owner: a new agent; the token comes back once, to this form only (never stored, never in a URL). */
export async function createPrinterAgentAction(_prev: unknown, fd: FormData): Promise<{ id?: string; token?: string; error?: string }> {
  const claims = await getSessionClaims('/sell');
  if (!claims || claims.seller_role !== 'owner') return { error: 'فقط مالک فروشگاه چاپگر مجازی را وصل می‌کند.' };
  try {
    const r = await withTenant(claims, (db) => createPrinterAgent(db, String(fd.get('name') ?? '')));
    revalidatePath('/sell/printer');
    return r;
  } catch { return { error: 'ساختن اتصال انجام نشد. دوباره تلاش کنید.' }; }
}
