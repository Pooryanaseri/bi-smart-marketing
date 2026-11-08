import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { AssistantChat } from './chat';
import { BRAND } from '@/lib/brand.mjs';

export const dynamic = 'force-dynamic';

/** «از کیمیا بپرس» (was «دستیار پیشخوان»): ask by typing or by voice; short answers from the store's own data (POST /api/v1/assistant/chat). */
export default async function AssistantPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>از {BRAND.name} بپرس</h1>
          <div className="muted">بپرس «چی بفروشم؟»، «به کی زنگ بزنم؟»، «چی سفارش بدم؟»؛ جواب کوتاه از داده خود فروشگاه</div>
        </div>
      </header>
      <AssistantChat />
    </main>
  );
}
