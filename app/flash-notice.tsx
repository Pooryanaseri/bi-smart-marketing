'use client';
// The one-line notice a failed form leaves behind (src/lib/flash.ts). Shown once: the cookie is cleared
// as soon as it is on screen, and the notice goes away on the next page. Each failure has its own id,
// so the same mistake made twice shows the notice again.
import { usePathname } from 'next/navigation';
import { useEffect, useRef, useState } from 'react';

export interface Flash { id: string; message: string }

export function FlashNotice({ flash }: { flash: Flash | null }) {
  const path = usePathname();
  const [shown, setShown] = useState<Flash | null>(flash);
  const at = useRef(path);
  useEffect(() => {
    if (!flash) return;
    setShown(flash);
    at.current = path;
    document.cookie = 'bi_flash=; Max-Age=0; path=/';
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new failure, not a new page, shows it
  }, [flash?.id]);
  useEffect(() => { if (path !== at.current) setShown(null); }, [path]);
  if (!shown) return null;
  return (
    <div className="notice danger-notice flash" role="alert">
      <span>{shown.message}</span>
      <button type="button" className="flash-close" onClick={() => setShown(null)} aria-label="بستن پیام">×</button>
    </div>
  );
}
