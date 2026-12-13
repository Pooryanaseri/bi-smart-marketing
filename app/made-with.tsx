import { signupEnabled } from '@/lib/local-session';
import { BRAND } from '@/lib/brand.mjs';

export function MadeWith() {
  if (!signupEnabled()) return null;
  return (
    <p className="made-with">
      <a href="/signup">ساخته‌شده با «{BRAND.name}»، هوش مصنوعی فروشگاه · برای فروشگاه شما هم، ۱۴ روز رایگان</a>
    </p>
  );
}
