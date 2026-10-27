import { cookies } from 'next/headers';
import { GIFT_COOKIE, GIFT_LINK, giftPage } from '@/lib/gift';
import { displayIdentifier } from '@/lib/local-auth.mjs';
import { toman } from '@/lib/explain.mjs';
import { faInt } from '@/lib/format';
import { claimGiftAction, requestGiftCodeAction, restartGiftAction } from './actions';
import { MadeWith } from '../../made-with';

export const dynamic = 'force-dynamic';

// A gift link (migration 0130): from a friend's digital receipt or from the store's story. Opening it records
// nothing; the number is proven by a code, the gift is checked again at the claim (GR-06), and the choice about
// messages is the visitor's own unticked box.
const ERRORS: Record<string, string> = {
  phone: 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  code: 'کد درست نیست یا منقضی شده است. کد تازه‌ترین پیامک را وارد کنید.',
  rate: 'تعداد درخواست‌ها زیاد بود. کمی بعد دوباره امتحان کنید.',
  expired: 'مهلت وارد کردن کد تمام شد. دوباره شماره را وارد کنید.',
  unavailable: 'ارسال پیامک الان ممکن نشد. کمی بعد دوباره امتحان کنید.',
  closed: 'این هدیه الان فعال نیست.',
};

function result(state: string, store: string, amount: number | undefined, days: number | undefined): { ok: boolean; text: string } {
  switch (state) {
    case 'gifted': return { ok: true, text: `${toman(amount)} هدیه در کیف پول شما نزد ${store} است. تا ${faInt(days ?? 0)} روز، هنگام خرید شماره همراهتان را بگویید تا از مبلغ خرید کم شود.` };
    case 'review': return { ok: true, text: `ثبت شد. ${store} آن را بررسی می‌کند و پس از تأیید، هدیه به کیف پول شما اضافه می‌شود.` };
    case 'rejected': return { ok: false, text: 'این هدیه برای این شماره فعال نشد.' };
    case 'already_customer': return { ok: false, text: `شما پیش‌تر از ${store} خرید کرده‌اید؛ این هدیه برای خرید اول است. از همراهی‌تان سپاسگزاریم.` };
    case 'already_claimed': return { ok: false, text: 'هدیه خرید اول برای این شماره قبلاً ثبت شده است.' };
    case 'own_link': return { ok: false, text: 'این پیوند هدیه خودتان است؛ آن را برای دوستتان بفرستید.' };
    default: return { ok: false, text: 'این هدیه الان فعال نیست.' };
  }
}

export default async function GiftPage({ params, searchParams }: {
  params: Promise<{ code: string }>; searchParams: Promise<{ step?: string; error?: string; state?: string; consent?: string }>;
}) {
  const { code } = await params;
  const { step, error, state, consent } = await searchParams;
  const page = await giftPage(code);
  const [cLink, phone] = ((await cookies()).get(GIFT_COOKIE)?.value ?? '').split(':');
  const codeStep = step === 'code' && cLink === code && Boolean(phone);
  const done = state ? result(state, page?.store ?? '', page?.amount, page?.days) : null;

  return (
    <main className="shell">
      <div className="card login gift-page">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!page ? <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p> : (
            <>
              <div className="gift-head">
                <span className="gift-badge" aria-hidden="true">🎁</span>
                <div>
                  <div className="muted">{page.kind === 'friend' ? `دوستتان این هدیه را از ${page.store} برایتان فرستاده` : page.store}</div>
                  <h1 style={{ margin: 0, fontSize: 22 }}>
                    {page.open || done ? `${toman(page.amount)} هدیه برای اولین خرید` : 'هدیه'}
                  </h1>
                </div>
              </div>
              {done ? (
                <p className={`notice ${done.ok ? 'success-notice' : ''}`} role="status">{done.text}</p>
              ) : !page.open ? (
                <p className="notice">این هدیه الان فعال نیست.</p>
              ) : (
                <>
                  {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
                  {!codeStep ? (
                    <form action={requestGiftCodeAction} style={{ display: 'grid', gap: 10 }}>
                      <input type="hidden" name="link" value={code} />
                      <p style={{ margin: 0 }}>
                        شماره همراهتان را وارد کنید؛ یک کد پیامک می‌شود. پس از تأیید، {toman(page.amount)} به کیف پول شما نزد {page.store} اضافه می‌شود
                        و تا {faInt(page.days ?? 0)} روز در خرید اول از مبلغ کم می‌شود.
                      </p>
                      <label style={{ display: 'grid', gap: 4 }}>شماره همراه
                        <input name="phone" inputMode="tel" autoComplete="tel" dir="ltr" placeholder="09121234567" required />
                      </label>
                      <button type="submit" className="btn btn-primary">دریافت کد</button>
                    </form>
                  ) : (
                    <>
                      <form action={claimGiftAction} style={{ display: 'grid', gap: 10 }}>
                        <input type="hidden" name="link" value={code} />
                        <p style={{ margin: 0 }}>کد پیامک‌شده به <bdi dir="ltr">{displayIdentifier(phone)}</bdi> را وارد کنید.</p>
                        <label style={{ display: 'grid', gap: 4 }}>کد ۶ رقمی
                          <input name="code" inputMode="numeric" autoComplete="one-time-code" dir="ltr" maxLength={6} required />
                        </label>
                        <label style={{ display: 'grid', gap: 4 }}>نام شما (اختیاری)
                          <input name="name" maxLength={80} autoComplete="given-name" />
                        </label>
                        <label className="consent-check">
                          <input type="checkbox" name="consent" value="yes" />
                          <span>مایلم پیامک خبرها و پیشنهادهای {page.store} را دریافت کنم (اختیاری؛ هر وقت بخواهید لغو می‌شود).</span>
                        </label>
                        <button type="submit" className="btn btn-primary">ثبت هدیه</button>
                      </form>
                      <form action={restartGiftAction}>
                        <input type="hidden" name="link" value={code} />
                        <button type="submit" className="btn">شماره دیگری وارد می‌کنم</button>
                      </form>
                    </>
                  )}
                </>
              )}
              {consent === 'pending' && <p className="muted" style={{ margin: 0 }}>این شماره قبلاً در فروشگاه ثبت بوده؛ دریافت پیامک را فروشگاه با شما هماهنگ می‌کند.</p>}
              <p className="muted" style={{ margin: 0 }}>شماره شما فقط نزد همین فروشگاه ثبت می‌شود و به کس دیگری داده نمی‌شود.</p>
            </>
          )}
        </div>
      </div>
      {GIFT_LINK.test(code) && <MadeWith kind="g" code={code} />}
    </main>
  );
}
