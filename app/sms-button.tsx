'use client';
import { useState } from 'react';
import { openSms } from './sms-permission';

export default function SmsButton({
  id,
  phone,
  text,
  inquiry = false,
}: {
  id: string;
  phone: string;
  text: string;
  inquiry?: boolean;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(false);
  return (
    <>
      <button
        type="button"
        className="btn btn-primary"
        disabled={busy}
        onClick={async () => {
          setBusy(true);
          try {
            const url = await openSms(id, phone, text, inquiry);
            if (url) window.location.assign(url);
            setError(!url);
          } catch {
            setError(true);
          } finally {
            setBusy(false);
          }
        }}
      >
        {busy ? 'بررسی مجوز…' : 'پیامک'}
      </button>
      {error && <small role="alert">مجوز یا شماره تأیید نشد. صفحه را تازه کن.</small>}
    </>
  );
}
