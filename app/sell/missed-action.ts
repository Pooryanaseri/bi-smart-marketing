'use server';
import {isoToJalali,jalaliToIso} from '@/lib/jalali.mjs';
import { saleClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { revalidatePath } from 'next/cache';
import { integer } from '@/lib/acquisition-plan';
export async function missed(_: string, form: FormData) {
  const c = await saleClaims();
  if (!c || !['owner', 'staff'].includes(c.seller_role ?? '')) return 'دسترسی ثبت فروش را بررسی کنید.';
  const v = (key: string) => String(form.get(key) ?? '').trim();
  const product = v('product'),
    text = v('text'),
    outcome = v('reason'),
    price = v('price') ? integer(v('price')) : null;
  if (
    !['too_expensive', 'out_of_stock', 'thinking', 'other'].includes(outcome) ||
    (!product && (text.length < 2 || text.length > 90)) ||
    (v('price') && (!price || price < 1))
  )
    return 'کالا و مبلغ اعلام‌شده را بررسی کنید.';
  if (form.has('sms_permission') && !v('phone')) return 'برای اجازه پیامک، شماره متقاضی را وارد کنید.';
  if(product&&text)return 'فقط یک کالا را انتخاب یا تایپ کنید.';
  if(!/^[a-f0-9-]{36}$/i.test(v('entry_key')))return 'فرم را دوباره باز کنید.';
  let requested_on=null;
  if(v('date')){
    const parts=v('date').replace(/[۰-۹]/g,d=>String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).split('/').map(Number);
    const [y,m,d]=parts;
    if(parts.length!==3||!(y>=1400&&y<1500&&m>=1&&m<=12&&d>=1&&d<=31))return 'تاریخ پیگیری را به شکل ۱۴۰۵/۱۰/۱۵ وارد کنید.';
    requested_on=jalaliToIso(y,m,d);
    const back=isoToJalali(requested_on);
    if(back.jy!==y||back.jm!==m||back.jd!==d)return 'تاریخ پیگیری معتبر نیست.';
  }
  if(v('assignee')&&!requested_on&&!v('phone')&&!v('handle'))return 'برای واگذاری، راه تماس یا موعد مراجعه حضوری لازم است.';
  try {
    await withTenant(c, async (db) => {
      await db.query('select public.record_inquiry($1::jsonb)', [
        {
          channel: 'in_store',
          product_id: product || null,
          product_text: product ? null : text,
          asked:
            outcome === 'too_expensive' ? 'price' : outcome === 'out_of_stock' ? 'availability' : 'other',
          quoted_price: price?.toString(),
          outcome,
          entry_key:v('entry_key'), requested_on,
          need:v('need')||null,barrier:v('barrier')||null,payment:v('payment')||null,capacity:v('capacity')||null,
          source:v('source')||null,timing:v('timing')||null,responsible:v('assignee')||null,
          phone: v('phone') || null,
          name: v('name') || null,
          handle: v('handle') || null,
          sms_permission: form.has('sms_permission'),
        },
      ]);
    });
  } catch {
    return 'ثبت تأیید نشد. شماره، شناسه، اتصال و فهرست استعلام‌ها را بررسی کنید.';
  }
  for (const path of ['/', '/growth', '/acquisition', '/acquisition/plan', '/inquiries', '/content/studio'])
    revalidatePath(path);
  return 'ثبت شد. هیچ فاکتور یا پیامکی ایجاد نشد.';
}
