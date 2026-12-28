import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import Link from 'next/link';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { listMessageTemplates, setMessageTemplate } from '@/modules/messages';
import { topics, type Topic } from '@/modules/hub/guide';
import { Editor } from './editor';
const path = '/settings/coach-copy';
async function save(f: FormData) {
  'use server';
  const c = await getSessionClaims(path);
  if (!c) redirect('/');
  const reset = f.get('reset') === '1';
  const body = reset ? '' : String(f.get('body') ?? '').trim(),
    key = String(f.get('topic'));
  if (
    !Object.hasOwn(topics, key) ||
    (!reset && !body) ||
    /[{}]/.test(
      body
        .replaceAll('{فروشگاه}', '')
        .replaceAll(key === 'referral_invite' ? '{referral_code}' : '{کالا}', ''),
    )
  )
    redirect(path + '?result=error');
  const result = await withTenant(c, async (db) => {
    await db.query('SELECT pg_advisory_xact_lock(hashtextextended($1,1))', [c.seller_id + key]);
    const t = (await listMessageTemplates(db)).find((x) => x.msg_type === key && x.step === 0);
    if (!t || (t.own_text ?? t.app_text ?? '') !== f.get('original')) return 'stale';
    await setMessageTemplate(db, key, 0, body);
    return 'saved';
  }).catch(() => 'error');
  if (result === 'saved') {
    revalidatePath('/settings');
    revalidatePath(path);
    revalidatePath('/');
  }
  redirect(path + '?result=' + result);
}
export default async function Page({ searchParams }: { searchParams: Promise<{ result?: string }> }) {
  const c = await getSessionClaims(path);
  if (!c) redirect('/');
  const data = await withTenant(c, async (db) => {
    const {
      rows: [row],
    } =
      await db.query(`select name,
exists(select from public.seller_members m where user_id=app.current_user_id() and status='active' and role='support' and support_data and not (support_blocks && ARRAY['marketing','settings']::text[])) supporter from public.sellers limit 1`);
    if (!row || !(c.seller_role === 'owner' || row.supporter))
      return null;
    return {
      store: row.name,
      templates: (await listMessageTemplates(db)).filter((t) => t.step === 0 && Object.hasOwn(topics, t.msg_type)),
    };
  });
  if (!data) redirect('/');
  const { result } = await searchParams;
  return (
    <main className="shell" style={{ display: 'grid', gap: 16, gridTemplateColumns: 'minmax(0,1fr)' }}>
      <h1>کارگاه پیامک جذب</h1>
      <p>
        مربی دو بازنویسی پیشنهاد می‌دهد. متن را پیش از ذخیره بخوان و با لحن فروشگاه هماهنگ کن. ذخیره متن،
        ارسال انجام نمی‌دهد و پیام‌های قبلاً ساخته‌شده را تغییر نمی‌دهد.
      </p>
      {c.seller_role === 'owner' && <Link href="/acquisition/hub">مرکز جذب</Link>}
      {result && (
        <p role="status" className="notice">
          {result === 'saved'
            ? 'متن ذخیره شد.'
            : result === 'stale'
              ? 'متن هم‌زمان عوض شده است. نسخه تازه را بررسی کن.'
              : 'ذخیره نشد. مجوز، طول متن، جای‌خالی‌ها و ادعاهای پیام را بررسی کن.'}
        </p>
      )}
      {data.templates.map((t) => (
        <Editor
          key={t.msg_type + (t.own_text ?? '')}
          custom={t.own_text !== null}
          topic={t.msg_type as Topic}
          body={t.own_text ?? t.app_text ?? ''}
          store={data.store}
          save={save}
        />
      ))}
    </main>
  );
}
