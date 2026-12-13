'use client';
import { useEffect } from 'react';
import { useRouter } from 'next/navigation';
export function Watch() {
  const router = useRouter();
  useEffect(() => {
    function refresh() {
      if (!document.hidden && !document.activeElement?.closest('form')) router.refresh();
    }
    const timer = setInterval(refresh, 60000);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      clearInterval(timer);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [router]);
  return (
    <button className="btn" type="button" onClick={() => router.refresh()}>
      به‌روزرسانی
    </button>
  );
}
