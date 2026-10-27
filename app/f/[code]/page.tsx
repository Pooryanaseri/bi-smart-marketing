import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { MadeWith } from '../../made-with';

export const dynamic = 'force-dynamic';

// The question after a purchase (migration 0100). Opening the page records nothing (link scanners open links too):
// the answer and the opt-out are each one button press (POST). No incentive is offered for an answer.
const CODE = /^[0-9A-Za-z]{10}$/;
const CHOICES: [number, string][] = [[5, 'خیلی راضی'], [4, 'راضی'], [3, 'معمولی'], [2, 'ناراضی'], [1, 'خیلی ناراضی']];

async function answer(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  const score = Number(formData.get('score'));
  const comment = String(formData.get('comment') ?? '').slice(0, 500);
  if (!CODE.test(code)) redirect('/f/invalid');
  const r = await withPublicActions(async (db) =>
    (await db.query<{ s: string }>('SELECT public.submit_feedback($1, $2, $3) AS s', [code, Number.isInteger(score) ? score : null, comment])).rows[0].s);
  redirect(`/f/${code}?state=${r === 'saved' ? 'thanks' : r}`);
}

async function optOut(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  if (!CODE.test(code)) redirect('/f/invalid');
  await withPublicActions((db) => db.query('SELECT public.opt_out_by_feedback($1)', [code]));
  redirect(`/f/${code}?state=opted_out`);
}

export default async function FeedbackPage({ params, searchParams }: { params: Promise<{ code: string }>; searchParams: Promise<{ state?: string }> }) {
  const { code } = await params;
  const { state } = await searchParams;
  const page = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query<{ p: { store: string; answered: boolean; open: boolean; score: number | null; review_url: string | null } | null }>(
        'SELECT public.feedback_page($1) AS p', [code])).rows[0].p)
    : null;
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!page ? <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p> : (
            <>
              <h1 style={{ margin: 0, fontSize: 20 }}>از خرید شما از {page.store} چقدر راضی بودید؟</h1>
              {(state === 'thanks' || (state !== 'opted_out' && page.answered)) && page.score === 5 && page.review_url && (
                <p style={{ margin: 0 }}>
                  خوشحالیم که راضی بودید. اگر دوست داشتید، همین را در صفحه عمومی {page.store} هم بنویسید تا دیگران پیدایش کنند (اختیاری):{' '}
                  <a className="btn" href={page.review_url} target="_blank" rel="noopener noreferrer">نوشتن نظر عمومی</a>
                </p>
              )}
              {state === 'thanks' || (state !== 'opted_out' && page.answered) ? <p className="notice">نظر شما ثبت شد. سپاسگزاریم.</p>
                : state === 'opted_out' ? <p className="notice">انجام شد. از این فروشگاه دیگر پیامک تبلیغاتی دریافت نمی‌کنید.</p>
                : !page.open ? <p className="notice">مهلت پاسخ به این پرسش تمام شده است.</p>
                : (
                  <form action={answer} style={{ display: 'grid', gap: 12 }}>
                    <input type="hidden" name="code" value={code} />
                    <fieldset style={{ border: 0, padding: 0, margin: 0, display: 'grid', gap: 8 }}>
                      <legend className="sr-only">میزان رضایت</legend>
                      {CHOICES.map(([v, label]) => (
                        <label key={v} className="inline-form"><input type="radio" name="score" value={v} required /> {label}</label>
                      ))}
                    </fieldset>
                    <label style={{ display: 'grid', gap: 4 }}>اگر خواستید، بیشتر بگویید (اختیاری)
                      <textarea name="comment" maxLength={500} rows={3} />
                    </label>
                    <button type="submit" className="btn btn-primary">ثبت نظر</button>
                  </form>
                )}
              {state !== 'opted_out' && (
                <form action={optOut}>
                  <input type="hidden" name="code" value={code} />
                  <button type="submit" className="btn">دیگر پیامک تبلیغاتی نفرستید</button>
                </form>
              )}
              <p className="muted" style={{ margin: 0 }}>پاسخ شما فقط برای همین فروشگاه است و برای بهتر کردن خدمت به کار می‌رود.</p>
            </>
          )}
        </div>
      </div>
      {CODE.test(code) && <MadeWith kind="f" code={code} />}
    </main>
  );
}
