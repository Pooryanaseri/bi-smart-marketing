import type { PoolClient } from 'pg';

/** The owner's team (0115, local login): who may log in to this store. The database checks the owner role. */
export interface TeamMember { support_blocks:string[]|null; support_data:boolean; pos_only: boolean | null; user_id: string; email: string | null; role: 'owner' | 'staff' | 'support'; status: 'active' | 'revoked'; created_at: string; is_me: boolean; display_name: string | null }

export const ROLE_FA: Record<string, string> = { owner: 'مالک', staff: 'کارمند (صندوق‌دار)', support: 'مربی' };

export async function listTeam(db: PoolClient): Promise<TeamMember[]> {
  return (await db.query(`SELECT t.*,to_jsonb(m)->'support_blocks' AS support_blocks,m.support_data, (to_jsonb(m)->>'pos_only')::boolean AS pos_only, m.display_name FROM public.team_members() t
    LEFT JOIN public.seller_members m ON m.user_id = t.user_id`)).rows;
}

/** Owner: what the team board calls a member («علی»); empty clears it (0146). */
export async function setMemberName(db: PoolClient, userId: string, name: string): Promise<void> {
  await db.query('SELECT public.set_member_display_name($1, $2)', [userId, name]);
}

/**
 * «تیم فروش» (0146): each member's sales in a period, from who recorded each valid invoice. The owner sees everyone;
 * a member sees only their own row. user_id null = sales no member recorded (imports, jobs, the shop integration).
 */
export interface ScoreRow {
  user_id: string | null; display_name: string | null; role: string | null; is_me: boolean | null; invoices: number; revenue: number;
  net_profit: number; profit_share: number | null; avg_invoice: number; identified_share: number; addons_shown: number; addons_accepted: number;
  manual_discount: number; discount_share: number | null;
}
export async function getScoreboard(db: PoolClient, from: string, to: string): Promise<ScoreRow[]> {
  return (await db.query('SELECT * FROM public.team_scoreboard($1::date, $2::date)', [from, to])).rows.map((r) => ({
    ...r, revenue: Number(r.revenue), net_profit: Number(r.net_profit), profit_share: r.profit_share == null ? null : Number(r.profit_share),
    avg_invoice: Number(r.avg_invoice), identified_share: Number(r.identified_share), manual_discount: Number(r.manual_discount),
    discount_share: r.discount_share == null ? null : Number(r.discount_share) }));
}

export async function inviteMember(db: PoolClient, email: string, role: 'owner' | 'staff' | 'support',verifier?:string,posOnly=false): Promise<void> {
  const {rows}=await db.query('SELECT public.team_invite_password($1, $2,$3) id', [email, role,verifier??null]);
  if(posOnly)await db.query('SELECT public.team_set_pos_only($1,true)',[rows[0].id]);
}

export async function setMemberStatus(db: PoolClient, userId: string, status: 'active' | 'revoked'): Promise<void> {
  await db.query('SELECT public.team_set_status($1, $2)', [userId, status]);
}

/** 0184: which supporters the owner lets enter data, and whether the store's tier allows it («همراه» up). */
export interface SupportAccess { tier_support: string | null; data_allowed: boolean; members: Record<string, boolean> }
export async function supportAccess(db: PoolClient): Promise<SupportAccess> {
  return (await db.query('SELECT public.team_support_access() AS a')).rows[0].a;
}
export async function setSupportData(db: PoolClient, user: string, on: boolean): Promise<void> {
  await db.query('SELECT public.team_set_support_data($1, $2)', [user, on]);
}

/** 0186: may this member prepare (products, imports, costs, wording…)? The owner, or a supporter the owner allowed
 *  (public.can_enter_data). Staff: no. Only a supporter costs a query. */
export async function mayPrepare(db: PoolClient, role: string | undefined): Promise<boolean> {
  if (role === 'owner') return true;
  if (role !== 'support') return false;
  return (await db.query('SELECT public.can_enter_data() AS ok')).rows[0].ok === true;
}
