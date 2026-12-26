import { withPublicActions } from '@/lib/db';
import { ipKey, normalizePhone } from '@/lib/local-auth.mjs';
import { headers } from 'next/headers';
import { redirect, notFound } from 'next/navigation';
import Visit from './visit';
import { Finder } from './finder';
import type { Item, Landing } from '@/modules/hub/guide';
import css from './join.module.css';
export const dynamic = 'force-dynamic';
const keyRE = /^[a-zA-Z0-9]{10}$/;
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
async function record(code: string, page: string, token: string, form: boolean) {
  'use server';
  if (!keyRE.test(code) || !uuid.test(page) || !uuid.test(token)) return;
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0].trim();
  await withPublicActions(async (db) => {
    await db.query('select public.hub_visit($1,$2,$3,$4,$5)', [
      code,
      page,
      token,
      !!form,
      ipKey(ip || 'local'),
    ]);
  });
}
async function submit(data: FormData) {
  'use server';
  const v = (k: string) => String(data.get(k) ?? '');
  const code = v('key'),
    id = v('page'),
    phone = normalizePhone(v('phone'));
  if (!keyRE.test(code) || !uuid.test(id) || !uuid.test(v('product'))) notFound();
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0].trim() || null;
  const state =
    phone && v('ok') === 'on'
      ? await withPublicActions(async (db) => {
          await db.query("SELECT set_config('app.hub_page',$1,true)", [id]);
          if (uuid.test(v('token')))
            await db.query("SELECT set_config('app.hub_token',$1,true)", [v('token')]);
          return (
            await db.query('SELECT public.storefront_request($1,$2,$3,$4,$5,$6) AS result', [
              code,
              v('product'),
              phone,
              v('name').slice(0, 70),
              v('sms') === 'on',
              ipKey(ip),
            ])
          ).rows[0].result;
        })
      : 'invalid';
  redirect('/join/' + code + '?p=' + id + '&state=' + state);
}
export default async function Page({
  params,
  searchParams,
}: {
  params: Promise<{ key: string }>;
  searchParams: Promise<{ p?: string; state?: string }>;
}) {
  const { key } = await params,
    { p, state } = await searchParams;
  if (!keyRE.test(key) || typeof p !== 'string' || !uuid.test(p)) notFound();
  const shop = await withPublicActions(async (db) => {
    await db.query("SELECT set_config('app.hub_page',$1,true)", [p]);
    return (await db.query('SELECT public.storefront_page($1) page', [key])).rows[0].page as {
      store: string;
      products: Item[];
      landing: Landing & { alternate?: string; reward?: { code: string; amount: number; days: number } };
    } | null;
  });
  if (!shop?.landing) return <main className="shell">این صفحه در حال حاضر فعال نیست.</main>;
  const l = shop.landing;
  return (
    <main className={css.page + ' ' + css[l.theme]}>
      <Visit
        key={p}
        record={record}
        code={key}
        page={p}
        title={l.title}
        alternate={l.alternate}
        detail={l.detail}
        store={shop.store}
      >
        {state && (
          <p className="notice" role="status">
            {state === 'sent'
              ? 'درخواستت ثبت شد. فروشگاه برای همین کالا باهات تماس می‌گیره.'
              : state === 'rate'
                ? 'تعداد درخواست‌ها زیاده. کمی بعد دوباره امتحان کن.'
                : 'شماره و اطلاعات درخواست رو بررسی کن.'}
          </p>
        )}
        {l.reward && (
          <section className="notice">
            <strong>{Number(l.reward.amount).toLocaleString('fa-IR')} تومان اعتبار خرید اول</strong>
            <p>
              برای کسی که قبلاً اینجا خرید نکرده و هدیه نگرفته، تا تکمیل ظرفیت. اعتبار پس از تأیید شماره،{' '}
              {Number(l.reward.days).toLocaleString('fa-IR')} روز قابل استفاده است.
            </p>
            <a className="btn" href={'/g/' + l.reward.code}>
              بررسی شرایط و دریافت هدیه
            </a>
          </section>
        )}
        <Finder
          code={key}
          landing={l}
          items={shop.products.filter((x) => !l.category || x.category === l.category)}
          submit={submit}
        />
      </Visit>
    </main>
  );
}
