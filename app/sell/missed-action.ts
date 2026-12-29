'use server';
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
  const note = [
    v('need'),
    v('barrier'),
    v('payment'),
    v('capacity') && 'بودجه/اقساط ' + v('capacity'),
    v('timing') && 'زمان ' + v('timing'),
    v('source'),
  ]
    .filter(Boolean)
    .join(' · ');
  if (note.length > 200 || v('name').length > 80) return 'اطلاعات را کوتاه‌تر وارد کنید.';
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
          note: note || 'درخواست بدون خرید در صندوق',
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
