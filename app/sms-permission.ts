'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { messageLinks, getCallList } from '@/modules/calls';
import { lead, todayContext } from '@/modules/acquisition/shop-floor';

export async function openSms(id: string, phone: string, text: string, inquiry: boolean) {
  const c = await getSessionClaims('/');
  const day = businessToday();
  if (!c || day !== analyticsAsOf() || process.env.MESSAGING_ENABLED !== 'true') return null;
  return withTenant(c, async (db) => {
    const { limits } = await todayContext(db, day);
    if (limits.noSms || limits.contacts) return null;
    const valid = inquiry ? await lead(db, day) : null;
    const match = inquiry
      ? valid?.id === id && valid?.phone === phone
      : (await getCallList(db, day)).some((row) => row.customer_id === id && row.phone === phone);
    return match && phone ? messageLinks(phone, text).sms : null;
  });
}
