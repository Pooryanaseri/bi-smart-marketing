'use client';

import { useEffect, useState } from 'react';

/**
 * Sharing the friend link: the phone's own share sheet (Bale, WhatsApp, Telegram, Instagram… whatever is installed),
 * direct WhatsApp and Telegram links, and copy. Nothing is sent from here; the customer chooses whom to send it to.
 */
export function ShareButtons({ url, text }: { url: string; text: string }) {
  const [copied, setCopied] = useState(false);
  const [canShare, setCanShare] = useState(false);       // known only in the browser (after hydration)
  useEffect(() => setCanShare(typeof navigator.share === 'function'), []);
  const full = url ? `${text}\n${url}` : text;          // a post without a link (weekly content) shares its text only
  return (
    <div className="share-row">
      {canShare && (
        <button type="button" className="btn btn-primary" onClick={() => navigator.share(url ? { text, url } : { text }).catch(() => {})}>
          فرستادن برای دوست
        </button>
      )}
      <a className="btn" href={`https://wa.me/?text=${encodeURIComponent(full)}`} target="_blank" rel="noopener noreferrer">واتس‌اپ</a>
      <a className="btn" href={url ? `https://t.me/share/url?url=${encodeURIComponent(url)}&text=${encodeURIComponent(text)}` : `https://t.me/share/url?url=${encodeURIComponent(text)}`} target="_blank" rel="noopener noreferrer">تلگرام</a>
      <button type="button" className="btn" onClick={() => navigator.clipboard?.writeText(full).then(() => setCopied(true)).catch(() => {})}>
        {copied ? 'کپی شد؛ در بله یا هر جا بفرستید' : url ? 'کپی پیوند (برای بله و …)' : 'کپی متن (برای بله، اینستاگرام و …)'}
      </button>
    </div>
  );
}
