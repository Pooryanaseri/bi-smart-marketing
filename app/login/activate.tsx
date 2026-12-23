'use client';
import { useEffect, useState } from 'react';
import { FilterLink } from '../filter-link';
import { activateAccount } from './actions';

export function ActivationForm() {
  const [token, setToken] = useState<string | null>(null);
  const [error, setError] = useState('');
  const [pending, setPending] = useState(false);
  useEffect(() => {
    // Fragments stay out of request URLs. Opening the link never consumes it.
    const value = location.hash.slice(1);
    if (value) {
      setToken(value);
      history.replaceState(history.state, '', location.pathname + location.search);
    } else setToken((t) => t ?? '');
  }, []);
  return (
    <>
      <h2>اولین ورود و ساخت رمز شخصی</h2>
      {token === null ? (
        <p>در حال بررسی پیوند…</p>
      ) : !token ? (
        <p>
          پیوند خصوصی را که مسئول حساب برایتان فرستاده باز کنید. اگر آن را ندارید یا صفحه را تازه کرده‌اید،
          پیوند اصلی را دوباره باز کنید. برای حساب تازه به رمز قبلی نیاز ندارید.
        </p>
      ) : (
        <form
          method="post"
          className="login-form"
          onSubmit={async (e) => {
            e.preventDefault();
            if (pending) return;
            const data = new FormData(e.currentTarget);
            data.set('invitation', token);
            setError('');
            setPending(true);
            try {
              const result = await activateAccount(data);
              if (result) setError(result);
            } catch {
              setError(
                'ارتباط قطع شد. اگر رمز ذخیره شده است، با همان رمز وارد شوید. در غیر این صورت پیوند اصلی را دوباره باز کنید.',
              );
            } finally {
              setPending(false);
            }
          }}
        >
          <p>
            همان شماره یا ایمیلی را که برای شما ثبت شده وارد کنید. رمزتان را فقط خودتان انتخاب کنید و برای کسی
            نفرستید.
          </p>
          <label htmlFor="email">شماره همراه یا ایمیل ثبت‌شده</label>
          <input id="email" name="email" autoComplete="username" required dir="ltr" maxLength={254} />
          <label htmlFor="password">رمز شخصی (حداقل ۱۵ نویسه)</label>
          <input
            id="password"
            name="password"
            type="password"
            autoComplete="new-password"
            minLength={15}
            maxLength={512}
            required
            dir="ltr"
          />
          <label htmlFor="confirm">تکرار رمز شخصی</label>
          <input
            id="confirm"
            name="confirm_password"
            type="password"
            autoComplete="new-password"
            minLength={15}
            maxLength={512}
            required
            dir="ltr"
          />
          {error && (
            <p className="notice danger-notice" role="alert">
              {error}
            </p>
          )}
          <button type="submit" className="btn btn-primary" disabled={pending}>
            {pending ? 'در حال ثبت…' : 'ساخت رمز و ورود'}
          </button>
        </form>
      )}
      <FilterLink href="/login">بازگشت به ورود</FilterLink>
    </>
  );
}
