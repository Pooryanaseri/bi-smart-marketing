'use client';

import { useActionState } from 'react';
import { createPrinterAgentAction } from './actions';

/** A new agent: its id and token appear here once, with the exact command to run on the shop computer. */
export function NewPrinterAgent({ appUrl }: { appUrl: string }) {
  const [state, action, pending] = useActionState(createPrinterAgentAction, {});
  const cmd = state.token
    ? `node kimia-printer-agent.mjs --url ${appUrl} --agent ${state.id} --token ${state.token} --forward <نشانی چاپگر واقعی، مثلاً 192.168.1.50:9100>`
    : '';
  return (
    <div style={{ display: 'grid', gap: 8 }}>
      <form action={action} className="inline-form">
        <input name="name" maxLength={60} placeholder="نام این کامپیوتر (مثلاً صندوق ۱)" aria-label="نام کامپیوتر" />
        <button type="submit" className="btn btn-primary" disabled={pending}>ساختن اتصال تازه</button>
      </form>
      {state.error && <p className="notice danger-notice" role="alert" style={{ margin: 0 }}>{state.error}</p>}
      {state.token && (
        <div className="notice" role="status" data-no-clamp>
          <p style={{ marginBlockStart: 0 }}><strong>رمز این اتصال فقط همین یک بار نشان داده می‌شود.</strong> این دستور را روی کامپیوتر فروشگاه اجرا کنید (یا در جای امنی نگه دارید):</p>
          <pre dir="ltr" style={{ whiteSpace: 'pre-wrap', wordBreak: 'break-all', margin: 0 }}>{cmd}</pre>
        </div>
      )}
    </div>
  );
}
