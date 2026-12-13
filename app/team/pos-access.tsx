import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import type { TeamMember } from '@/modules/team';

async function changeAccess(data: FormData) {
  'use server';
  return guarded(async () => {
    const claims = await getSessionClaims('/team');
    const mode = data.get('mode');
    if (claims?.seller_role !== 'owner' || (mode !== 'pos' && mode !== 'staff')) redirect('/');
    await withTenant(claims, db => db.query('SELECT public.team_set_pos_only($1,$2)', [data.get('member'), mode === 'pos']));
    redirect('/team');
  });
}

export function PosAccess({ member }: { member: TeamMember }) {
  if (member.role !== 'staff' || member.status !== 'active') return null;
  if (member.pos_only == null) return <p className="muted">برای فعال‌سازی «فقط صندوق» ابتدا پایگاه داده را به‌روزرسانی کنید.</p>;
  return <form action={changeAccess}>
    <input type="hidden" name="member" value={member.user_id} />
    <strong>{member.pos_only ? 'فقط صندوق' : 'دسترسی عادی کارمند'}</strong>{' '}
    <button className="btn" name="mode" value={member.pos_only ? 'staff' : 'pos'}>
      {member.pos_only ? 'بازگرداندن دسترسی عادی' : 'محدود کردن به صندوق'}
    </button>
  </form>;
}
