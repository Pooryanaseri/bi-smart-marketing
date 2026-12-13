import { PosAccess } from './pos-access';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { listTeam, ROLE_FA, supportAccess } from '@/modules/team';
import { supportWeekSummary } from '@/modules/support';
import { analyticsAsOf } from '@/lib/as-of';
import { inviteMemberAction, memberNameAction, memberStatusAction, supportDataAction } from '../actions';

export const dynamic = 'force-dynamic';

/** Who may log in to this store (local login, 0115): the owner adds an email, the person logs in with a code. */
export default async function TeamPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/');
  const local = authProvider() === 'local';
  const { team, access, week } = await withTenant(claims, async (db) => ({ team: await listTeam(db), access: await supportAccess(db), week: await supportWeekSummary(db, analyticsAsOf()) }));
  const hasSupport = team.some((m) => m.role === 'support' && m.status === 'active');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تیم</h1>
          <div className="muted">چه کسانی می‌توانند وارد این فروشگاه شوند · هر تغییر در سابقه ممیزی ثبت می‌شود</div>
        </div>
        <div className="topbar-actions"><Link href="/settings" className="btn">تنظیمات</Link></div>
      </header>
      <p className="notice">برای صندوق‌دار، حساب کارمند را به «فقط صندوق» محدود کنید. سپس در <Link href="/settings/branches">شعبه‌ها و صندوق‌ها</Link> دستگاه را متصل کنید و از حساب مالک خارج شوید.</p>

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
                شماره همراه یا ایمیل را وارد کنید. آن شخص در صفحه ورود همان را می‌زند و با کدی که پیامک یا ایمیل می‌شود وارد می‌شود. رمز عبوری در کار نیست.
                «کارمند» فروش و مشتری‌ها را می‌بیند؛ تصمیم‌های پرخطر (قیمت، تخفیف، پیام انبوه، نسیه) فقط با «مالک» است.
                «پشتیبان» پشتیبان سرویس است: تحلیل‌های شما (برنامه هدف، قیمت خرید کالاها، نشتی سود، وضعیت سامانه) را می‌بیند و پیشرفت کار را دنبال می‌کند.
                در سطح «پایه» فقط ناظر است و داده وارد نمی‌کند؛ از «همراه» به بالا اگر اجازه بدهید، مشتری‌ها و فاکتورها را هم وارد می‌کند.
                هیچ‌وقت چیزی را تأیید یا ارسال نمی‌کند و به حسابداری، اشتراک و تیم دسترسی ندارد. با «برداشتن دسترسی» همان لحظه بیرون می‌رود.
              </p>
              <form action={inviteMemberAction} className="inline-form">
                <input type="text" name="email" required maxLength={254} placeholder="۰۹۱۲۱۲۳۴۵۶۷ یا name@example.ir" aria-label="شماره همراه یا ایمیل" dir="ltr" />
                <select name="role" defaultValue="staff" aria-label="نقش">
                  <option value="staff">کارمند</option>
                  <option value="owner">مالک</option>
                  <option value="support">پشتیبان</option>
                </select>
                <button type="submit" className="btn btn-primary">افزودن</button>
              </form>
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
                    {m.role === 'support' && m.status === 'active' && (
                      <div style={{ marginBlockStart: 4 }}>
                        {access.members[m.user_id] && access.data_allowed ? <span className="badge success">ورود داده: مجاز</span>
                          : <span className="badge neutral">ناظر</span>}
                        {access.data_allowed ? (
                          <form action={supportDataAction} className="inline-form" style={{ marginBlockStart: 4 }}>
                            <input type="hidden" name="userId" value={m.user_id} />
                            <input type="hidden" name="on" value={access.members[m.user_id] ? 'false' : 'true'} />
                            <button type="submit" className="btn">{access.members[m.user_id] ? 'برداشتن اجازه ورود داده' : 'اجازه ورود مشتری و فاکتور'}</button>
                          </form>
                        ) : <div className="muted">در سطح «پایه» پشتیبان فقط ناظر است.</div>}
                      </div>
                    )}
                  </td>
                  <td>{m.status === 'active' ? 'فعال' : 'بدون دسترسی'}</td>
                  <td>{faDate(m.created_at)}</td>
                  <td>{!m.is_me && (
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
            {hasSupport && <p className="muted">کار پشتیبان این هفته: {faInt(week.tasks)} کار، {faInt(week.minutes)} دقیقه (از «میز پشتیبان»).</p>}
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
