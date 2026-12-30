import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { areas, capabilities } from '@/lib/support-policy';
import type { TeamMember } from '@/modules/team';

async function save(form: FormData) {
  'use server';
  return guarded(async () => {
    const claims = await getSessionClaims('/team');
    if (claims?.seller_role !== 'owner') redirect('/');
    const denied = areas.filter((k) => !form.has(k));
    await withTenant(claims, (db) =>
      db.query('SELECT public.support_permissions($1,$2::text[],$3)', [form.get('id'), denied, form.has('entry')]),
    );
    redirect('/team?permissions=saved#support-access');
  });
}
export function SupportAccess({ team }: { team: TeamMember[] }) {
  const people = team.filter((m) => m.role === 'support' && m.status === 'active');
  if (!people.length) return null;
  return (
    <section id="support-access" className="card card-body">
      <h2>دسترسی مربیان</h2>
      <p>
        محدودکردن دسترسی به مشتری، بازاریابی، کالا، تنظیمات، مالی، هدف، گزارش، فروش، کارها، دستیار یا ثبت داده می‌تواند تأیید پیشنهادها را متوقف کند. برای بستن هر بخش، تیک آن را بردارید و ذخیره کنید. صفحه‌ای که اطلاعات چند بخش را نشان می‌دهد فقط با دسترسی به همه
        آن‌ها باز می‌شود. مجوزها در سطح بخش هستند. برای نمونه بستن خروجی، مشاهده اطلاعات روی صفحه را محدود نمی‌کند.
      </p>
      {people.map((m) => (
        <details key={m.user_id}>
          <summary>
            <strong>{m.display_name || m.email || m.user_id.slice(0, 8)}</strong> ·{' '}
            {m.support_blocks == null
              ? 'نیاز به به‌روزرسانی پایگاه داده'
              : (m.support_blocks.length + Number(!m.support_data)).toLocaleString('fa-IR') + ' مجوز بسته'}
          </summary>
          {m.support_blocks != null && (
            <form action={save}>
              <input type="hidden" name="id" value={m.user_id} />
              <div
                style={{
                  display: 'grid',
                  gridTemplateColumns: 'repeat(auto-fit,minmax(min(100%,240px),1fr))',
                  gap: 12,
                  marginBlock: 16,
                }}
              >
                <label>
                  <input type="checkbox" name="entry" defaultChecked={m.support_data} /> ثبت و ویرایش داده‌های عملیاتی
                </label>
                {areas.filter(k=>k!=='activation').map((k) => (
                  <label key={k}>
                    <input type="checkbox" name={k} defaultChecked={!m.support_blocks?.includes(k)} /> {capabilities[k]}
                  </label>
                ))}
              </div>
              <p className="muted">
                بستن ثبت داده، ورود اطلاعات عملیاتی را در تمام بخش‌ها متوقف می‌کند. ثبت اشتراک فقط در اختیار مدیر اپ است.
              </p>
              <button className="btn btn-primary">ذخیره دسترسی‌ها</button>
            </form>
          )}
        </details>
      ))}
    </section>
  );
}
