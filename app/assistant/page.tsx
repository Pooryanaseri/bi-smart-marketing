import { GrowthBrief } from '../growth/brief';
import { readJournal } from '@/modules/coaching';
import { withTenant } from '@/lib/db';
import { HORIZON_FA } from '@/lib/goal.mjs';
import { llmEnabled } from '@/modules/assistant';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { AssistantChat } from './chat';
import { BRAND } from '@/lib/brand.mjs';

export const dynamic = 'force-dynamic';

/** «کیمیاگر» (was «دستیار پیشخوان»): ask by typing or by voice; short answers from the store's own data (POST /api/v1/assistant/chat). */
export default async function AssistantPage({searchParams}: {searchParams: Promise<{h?:string}>}) {
  const claims = await getSessionClaims('/assistant');
  if (!claims) redirect('/');
  const h = Number((await searchParams).h);
  const initialQuestion = [3,6,12].includes(h) ? 'کدام اقدام برای هدف '+HORIZON_FA[h]+' مناسب است؟' : '';
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>{BRAND.assistant}</h1>
          <div className="muted">{BRAND.assistantLine}: «چی بفروشم؟»، «به کی زنگ بزنم؟»، «چی سفارش بدم؟»</div>
        </div>
      </header>
      <p className="muted">{llmEnabled() ? 'گزارش فروشگاه در کیمیا محاسبه می‌شود. برای پیشنهاد عمومی، فقط عنوان موضوع از فهرست مشخص به مدل بیرونی می‌رسد.' : 'پاسخ متنی در سامانه کیمیا و با داده همین فروشگاه تهیه می‌شود.'}</p>
      {claims.seller_role==='owner' && <GrowthBrief journal={await withTenant(claims,db=>readJournal(db,true))}/>}
      <AssistantChat owner={claims.seller_role==='owner'} initialQuestion={initialQuestion} />
    </main>
  );
}
