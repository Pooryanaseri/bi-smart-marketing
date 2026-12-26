'use client';
import { useEffect, useState } from 'react';
import { poster } from './poster';
import QRCode from 'qrcode-terminal/vendor/QRCode';
export default function Share({
  path,
  message,
  card,
}: {
  path: string;
  message?: string;
  card?: { store: string; title: string };
}) {
  const [url, set] = useState(''),
    [qr, draw] = useState(''),
    [done, copy] = useState(false);
  useEffect(() => {
    set(window.location.origin + path);
    draw('');
    copy(false);
  }, [path]);
  function generate() {
    const q = new QRCode(0, 0);
    q.addData(url);
    q.make();
    const count = q.getModuleCount();
    let d = '';
    for (let i = 0; i < count; i++)
      for (let j = 0; j < count; j++) if (q.isDark(i, j)) d += 'M' + (j + 4) + ' ' + (i + 4) + 'h1v1h-1z';
    draw(
      'data:image/svg+xml;charset=utf-8,' +
        encodeURIComponent(
          '<svg xmlns="http://www.w3.org/2000/svg" width="640" height="640" viewBox="0 0 ' +
            (count + 8) +
            ' ' +
            (count + 8) +
            '" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="white"/><path d="' +
            d +
            '"/></svg>',
        ),
    );
  }
  return (
    <div className="inline-form">
      {card && url && (
        <button
          type="button"
          className="btn"
          onClick={() =>
            poster(url, card.store, card.title).catch(() =>
              window.alert('ساخت کارت ممکن نشد. رمزینه را جدا ذخیره کن.'),
            )
          }
        >
          دریافت کارت چاپی با رمزینه
        </button>
      )}
      {message && (
        <button
          type="button"
          className="btn"
          onClick={async () => {
            const text = message + '\n' + url;
            try {
              await navigator.clipboard.writeText(text);
              copy(true);
            } catch {
              window.prompt('دعوت و پیوند', text);
            }
          }}
        >
          کپی دعوت همراه پیوند
        </button>
      )}
      <a href={path} target="_blank" rel="noreferrer">
        دیدن صفحه
      </a>
      <button
        type="button"
        className="btn"
        onClick={async () => {
          try {
            await navigator.clipboard.writeText(url);
            copy(true);
          } catch {
            window.prompt('پیوند', url);
          }
        }}
      >
        {done ? 'کپی شد' : 'کپی پیوند'}
      </button>
      {qr ? (
        <a download="kimia-qr.svg" href={qr}>
          ذخیره رمزینه برای چاپ
        </a>
      ) : (
        <button type="button" className="btn" onClick={generate}>
          ساخت رمزینه
        </button>
      )}
    </div>
  );
}
