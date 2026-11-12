import { signupEnabled } from '@/lib/local-session';
import { BRAND } from '@/lib/brand.mjs';

/**
 * The footer of every public page (migration 0138): the store's customers see what the store uses, and a store that
 * signs up from here brings a free month to both stores after its first payment. Shown only while signup is open.
 */
export function MadeWith({ kind, code }: { kind: 's' | 'g' | 'i' | 'p' | 'm' | 'f' | 'w'; code: string }) {
  if (!signupEnabled()) return null;
  return (
    <p className="made-with">
      <a href={`/join?k=${kind}&c=${encodeURIComponent(code)}`}>ساخته‌شده با «{BRAND.name}»، هوش مصنوعی فروشگاه · برای فروشگاه شما هم، ۱۴ روز رایگان</a>
    </p>
  );
}
