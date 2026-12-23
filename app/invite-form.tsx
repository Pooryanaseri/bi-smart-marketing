'use client';
import { useRef, useState, type ReactNode } from 'react';
import type { Invitation } from '@/lib/activation.mjs';

type Delivery = { invitations: Invitation[]; destination: string };
export function InviteForm({
  action,
  children,
  ...props
}: {
  action: (data: FormData) => Promise<Delivery | void>;
  children: ReactNode;
  className?: string;
}) {
  const [delivery, setDelivery] = useState<Delivery | null>(null);
  const [copied, setCopied] = useState('');
  const [pending, setPending] = useState(false);
  const lock = useRef(false);
  const modal = useRef<HTMLDialogElement>(null);
  async function submit(data: FormData) {
    if (lock.current) return;
    lock.current = true;
    setPending(true);
    try {
      const result = await action(data);
      if (result) {
        setDelivery(result);
        modal.current?.showModal();
      }
    } finally {
      lock.current = false;
      setPending(false);
    }
  }
  return (
    <>
      <form {...props} action={submit} aria-busy={pending}>
        {children}
        {pending && <span role="status">در حال ثبت…</span>}
      </form>
      <dialog
        ref={modal}
        aria-label="دعوت‌نامه خصوصی"
        onCancel={(e) => e.preventDefault()}
        style={{
          width: 'min(94vw, 480px)',
          maxHeight: '90dvh',
          border: '1px solid var(--border)',
          borderRadius: 18,
          background: 'var(--surface)',
          color: 'var(--text)',
          padding: 20,
        }}
      >
        {delivery && (
          <>
            <h2>پیوند تعیین رمز آماده است</h2>
            <p>
              هر پیوند را پس از بررسی هویت، فقط برای همان شخص بفرستید. تا ۲۴ ساعت و فقط یک بار قابل استفاده
              است. پس از بستن این پنجره دوباره نمایش داده نمی‌شود.
            </p>
            {delivery.invitations.map(({ label, token }) => {
              const link = location.origin + '/login?step=activate#' + token;
              return (
                <div key={label} style={{ display: 'grid', gap: 8, marginBlock: 16 }}>
                  <strong>
                    <bdi>{label}</bdi>
                  </strong>
                  <textarea
                    dir="ltr"
                    readOnly
                    aria-label={'پیوند ' + label}
                    rows={3}
                    value={link}
                    onFocus={(e) => e.target.select()}
                    style={{ width: '100%', fontSize: 16 }}
                  />
                  <button
                    type="button"
                    className="btn btn-primary"
                    onClick={async () => {
                      try {
                        await navigator.clipboard.writeText(link);
                        setCopied(label);
                      } catch {
                        setCopied('manual');
                      }
                    }}
                  >
                    {copied === label ? 'کپی شد' : 'کپی پیوند'}
                  </button>
                </div>
              );
            })}
            {copied === 'manual' && <p role="status">متن پیوند را لمس و کپی کنید.</p>}
            <button
              type="button"
              className="btn"
              onClick={() => {
                modal.current?.close();
                location.replace(delivery.destination);
              }}
            >
              پایان و بستن
            </button>
          </>
        )}
      </dialog>
    </>
  );
}
