import { llmEnabled } from '@/modules/assistant';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { AssistantChat } from './chat';
import { BRAND } from '@/lib/brand.mjs';

export const dynamic = 'force-dynamic';

/** «کیمیاگر» (was «دستیار پیشخوان»): ask by typing or by voice; short answers from the store's own data (POST /api/v1/assistant/chat). */
export default async function AssistantPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>{BRAND.assistant}</h1>
          <div className="muted">{BRAND.assistantLine}: «چی بفروشم؟»، «به کی زنگ بزنم؟»، «چی سفارش بدم؟»</div>
        </div>
      </header>
      <p className="muted">{llmEnabled() ? 'مدل بیرونی فعال است. متن پرسش، حداکثر شش پیام اخیر و داده مرتبط ممکن است برای تولید پاسخ ارسال شود. شماره یا اطلاعات خصوصی را در متن ننویسید.' : 'پاسخ متنی در سامانه کیمیا و با داده همین فروشگاه تهیه می‌شود.'}</p>
      <AssistantChat />
    </main>
  );
}
