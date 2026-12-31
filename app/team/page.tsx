import { InviteForm } from '../invite-form';
import { resetManagedPassword } from '../password-reset-actions';
import { SupportAccess } from './support-access';
import { PosAccess } from './pos-access';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { listTeam, ROLE_FA } from '@/modules/team';
import { supportWeekSummary } from '@/modules/support';
import { analyticsAsOf } from '@/lib/as-of';
import { inviteMemberAction, memberNameAction, memberStatusAction } from '../actions';

export const dynamic = 'force-dynamic';

/** Who may log in to this store (local login, 0115): the owner adds an email, the member chooses a password via a private invitation. */
export default async function TeamPage({searchParams}:{searchParams:Promise<{permissions?:string}>}) {
  const claims = await getSessionClaims('/team');
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/');
  const local = authProvider() === 'local';
  const { team, week } = await withTenant(claims, async (db) => ({ team: await listTeam(db), week: await supportWeekSummary(db, analyticsAsOf()) }));
  const hasSupport = team.some((m) => m.role === 'support' && m.status === 'active');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تیم</h1>
          <Link href="/acquisition/hub">تنظیمات پیامک جذب</Link>
          <div className="muted">چه کسانی می‌توانند وارد این فروشگاه شوند · هر تغییر در سابقه ممیزی ثبت می‌شود</div>
        </div>
        <div className="topbar-actions"><Link href="/settings" className="btn">تنظیمات</Link></div>
      </header>
      <p><Link className="btn" href="/care">تماس با سرپرست، شکایت و مشاهده عملکرد</Link></p>
      {(await searchParams).permissions==='saved' && <p role="status" className="notice">مجوزهای مربی ذخیره شد.</p>}
      <SupportAccess team={team}/>
      <p className="notice">کارمند و صندوق‌دار یک حساب دارند. برای محدود کردن دسترسی به ثبت فروش، «فقط صندوق» را فعال کنید. سپس در <Link href="/settings/branches">شعبه‌ها و صندوق‌ها</Link> دستگاه را متصل کنید و از حساب مالک خارج شوید.</p>

      {!local ? (
        <>
          <p className="notice">ورود با Supabase تنظیم شده است؛ اعضا را در Supabase اضافه کنید و عضویتشان را در جدول seller_members ثبت کنید.</p>
          <section className="section" aria-labelledby="names-h">
            <div className="section-head"><h2 id="names-h">نام اعضا در تیم فروش</h2></div>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">نقش</th><th scope="col">نام در تیم فروش</th></tr></thead>
              <tbody>{team.map((m) => (
                <tr key={m.user_id}>
                  <td>{ROLE_FA[m.role] ?? m.role}<PosAccess member={m} />{m.is_me && <span className="muted"> (شما)</span>}</td>
                  <td><MemberNameForm id={m.user_id} name={m.display_name} /></td>
                </tr>
              ))}</tbody>
            </table></div></div>
          </section>
        </>
      ) : (
        <>
          <section className="section" aria-labelledby="add-h">
            <div className="section-head"><h2 id="add-h">افزودن عضو</h2></div>
            <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
              <p className="muted" style={{ margin: 0 }}>
                شماره همراه یا ایمیل را وارد کنید. پیوند خصوصی را فقط به همان فرد بدهید تا خودش رمز تعیین کند. دسترسی صندوق‌دار از لحظه دعوت فقط به صندوق محدود است.
                «کارمند» به ثبت فروش و پیگیری مشتریان دسترسی دارد و سود، اهداف مالی و حسابداری را نمی‌بیند؛ تصمیم‌های پرخطر (قیمت، تخفیف، پیام انبوه، نسیه) فقط با «مالک» است.
                تخصیص و تغییر مربی با مدیر یا سرپرست کیمیا است. مجوزهای کاری مربی جدید به‌صورت پیش‌فرض باز است، از جمله مشاهده اطلاعات مشتری، سود و اطلاعات مالیاتی. پس از افزودن، مجوزها را از بخش دسترسی مربیان تنظیم کنید.
              </p>
              <InviteForm action={inviteMemberAction} className="inline-form">
                <input type="text" name="email" required maxLength={254} placeholder="۰۹۱۲۱۲۳۴۵۶۷ یا name@example.ir" aria-label="شماره همراه یا ایمیل" dir="ltr" />
                <select name="role" defaultValue="cashier" aria-label="نقش">
                  <option value="cashier">صندوق‌دار · فقط صندوق</option><option value="staff">کارمند · دسترسی به فروش و مشتریان</option>
                  <option value="owner">مالک</option>

                </select>
                <label><input type="checkbox" name="existing"/> این فرد از قبل حساب دارای رمز دارد</label><button type="submit" className="btn btn-primary">افزودن</button>
              </InviteForm>
            </div></div>
          </section>

          <section className="section" aria-labelledby="list-h">
            <div className="section-head"><h2 id="list-h">اعضا</h2></div>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">شماره یا ایمیل</th><th scope="col">نام در تیم فروش</th><th scope="col">نقش</th><th scope="col">وضعیت</th><th scope="col">از</th><th scope="col" /></tr></thead>
              <tbody>{team.map((m) => (
                <tr key={m.user_id}>
                  <td>{m.email ? <bdi dir="ltr">{displayIdentifier(m.email)}</bdi> : <span className="muted">شماره یا ایمیل ورود ثبت نشده (با «افزودن» بدهید)</span>}{m.is_me && <span className="muted"> (شما)</span>}</td>
                  <td><MemberNameForm id={m.user_id} name={m.display_name} /></td>
                  <td>
                    {ROLE_FA[m.role] ?? m.role}<PosAccess member={m} />
                  </td>
                  <td>{m.status === 'active' ? 'فعال' : 'بدون دسترسی'}</td>
                  <td>{faDate(m.created_at)}</td>
                  <td>{!m.is_me && m.role==='staff'&&m.status==='active'&&<details><summary>بازنشانی رمز و قطع نشست‌های قبلی</summary><InviteForm action={resetManagedPassword} className="inline-form"><input type="hidden" name="route" value="team"/><input type="hidden" name="person" value={m.user_id}/><button className="btn">ساخت پیوند تازه</button></InviteForm></details>}{!m.is_me && (m.role!=='support'||m.status==='active') && (
                    <form action={memberStatusAction} className="inline-form">
                      <input type="hidden" name="userId" value={m.user_id} />
                      <input type="hidden" name="status" value={m.status === 'active' ? 'revoked' : 'active'} />
                      <button type="submit" className="btn">{m.status === 'active' ? 'برداشتن دسترسی' : 'بازگرداندن دسترسی'}</button>
                    </form>
                  )}</td>
                </tr>
              ))}</tbody>
            </table></div></div>
            <p className="muted">با برداشتن دسترسی، آن شخص همان لحظه از همه دستگاه‌ها خارج می‌شود.</p>
            {hasSupport && <p className="muted">کار مربی این هفته: {faInt(week.tasks)} کار، {faInt(week.minutes)} دقیقه (از «میز مربی»).</p>}
          </section>
        </>
      )}
    </main>
  );
}

/** What the team board calls a member (0146). */
function MemberNameForm({ id, name }: { id: string; name: string | null }) {
  return (
    <form action={memberNameAction} className="inline-form">
      <input type="hidden" name="userId" value={id} />
      <label className="sr-only" htmlFor={`name-${id}`}>نام</label>
      <input id={`name-${id}`} name="name" defaultValue={name ?? ''} maxLength={40} placeholder="مثلاً علی" style={{ inlineSize: 110 }} />
      <button type="submit" className="btn">ذخیره</button>
    </form>
  );
}
