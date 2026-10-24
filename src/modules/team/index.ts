import type { PoolClient } from 'pg';

/** The owner's team (0115, local login): who may log in to this store. The database checks the owner role. */
export interface TeamMember { user_id: string; email: string | null; role: 'owner' | 'staff'; status: 'active' | 'revoked'; created_at: string; is_me: boolean }

export const ROLE_FA: Record<string, string> = { owner: 'مالک', staff: 'کارمند' };

export async function listTeam(db: PoolClient): Promise<TeamMember[]> {
  return (await db.query('SELECT * FROM public.team_members()')).rows;
}

export async function inviteMember(db: PoolClient, email: string, role: 'owner' | 'staff'): Promise<void> {
  await db.query('SELECT public.team_invite($1, $2)', [email, role]);
}

export async function setMemberStatus(db: PoolClient, userId: string, status: 'active' | 'revoked'): Promise<void> {
  await db.query('SELECT public.team_set_status($1, $2)', [userId, status]);
}
