// Audit trail — public contract of the module (GR-02). Rows are written only by
// database triggers (migration 0010); this module reads them (owner-only by RLS).
import type { PoolClient } from 'pg';
import { faDec } from '@/lib/format';

export interface AuditEntry {
  seq: number;
  action: string;
  entity: string;
  actorRole: string;
  before: Record<string, unknown> | null;
  after: Record<string, unknown> | null;
  createdAt: string;
}

export interface ChainStatus {
  rows: number;
  ok: boolean;
  firstBrokenSeq: number | null;
}

export async function getAuditTrail(db: PoolClient, limit = 15): Promise<{ entries: AuditEntry[]; chain: ChainStatus }> {
  const { rows } = await db.query(
    'SELECT seq, action, entity, actor_role, before, after, created_at FROM public.audit_log ORDER BY seq DESC LIMIT $1',
    [limit]
  );
  const chain = (await db.query('SELECT public.verify_audit_chain() AS r')).rows[0].r;
  return {
    entries: rows.map((r) => ({
      seq: Number(r.seq), action: r.action, entity: r.entity, actorRole: r.actor_role,
      before: r.before, after: r.after, createdAt: new Date(r.created_at).toISOString(),
    })),
    chain: { rows: Number(chain.rows), ok: chain.ok, firstBrokenSeq: chain.first_broken_seq === null ? null : Number(chain.first_broken_seq) },
  };
}

const ENTITY_LABEL: Record<string, string> = {
  campaign: 'کمپین', messaging_settings: 'تنظیمات پیام‌رسانی', analytics_settings: 'تنظیمات تحلیل',
  calendar_event: 'رویداد تقویم', membership: 'عضویت', seller: 'فروشگاه', customer: 'مشتری',
};
const VERB_LABEL: Record<string, string> = {
  created: 'ایجاد شد', updated: 'تغییر کرد', deleted: 'حذف شد', status_changed: 'وضعیت تغییر کرد',
};
export const ROLE_LABEL: Record<string, string> = {
  owner: 'مالک', staff: 'کارمند', system: 'سامانه', app_worker: 'کار خودکار سرور', app_definer: 'سامانه',
  none: 'نامشخص', invalid_subject: 'نامعتبر',
};
const STATUS_LABEL: Record<string, string> = {
  draft: 'پیش‌نویس', pending_approval: 'در انتظار تأیید', approved: 'تأییدشده', rejected: 'ردشده',
  running: 'در حال اجرا', completed: 'پایان‌یافته', measured: 'سنجیده‌شده', cancelled: 'لغوشده',
  active: 'فعال', revoked: 'لغوشده', suspended: 'معلق', closed: 'بسته',
};
const FIELD_LABEL: Record<string, string> = {
  messaging_enabled: 'ارسال پیام', daily_message_cap: 'سقف روزانه', bulk_audience_threshold: 'آستانه ارسال انبوه',
  high_risk_threshold: 'آستانه ریسک', max_discount_pct: 'سقف تخفیف', large_discount_pct: 'آستانه تخفیف بزرگ',
  quiet_hours_start: 'شروع ساعت سکوت', quiet_hours_end: 'پایان ساعت سکوت', budget: 'بودجه', role: 'نقش',
  wallet_credit_pct_of_aov: 'سهم شارژ کیف پول از میانگین سبد', wallet_credit_max: 'سقف شارژ کیف پول',
  wallet_credit_valid_days: 'مهلت شارژ کیف پول', unproven_wallet_uplift_pp: 'اثر فرضی شارژ کیف پول',
  targeted_discount_pct: 'درصد تخفیف هدفمند', unproven_discount_uplift_pp: 'اثر فرضی تخفیف', unproven_message_uplift_pp: 'اثر فرضی پیام',
};

/** One readable Persian line per entry, built only from the stored before/after. */
export function describeAudit(e: AuditEntry): string {
  const [, verb] = e.action.split('.');
  const what = ENTITY_LABEL[e.entity] ?? e.entity;
  const label = (r: Record<string, unknown> | null) =>
    typeof r?.name === 'string' ? r.name : typeof r?.title === 'string' ? r.title : null;
  const nm = label(e.after) ?? label(e.before);
  const name = nm ? `«${nm}»` : '';
  if (e.action === 'customer.erased') {
    const reason = typeof e.after?.reason === 'string' ? ` — دلیل: ${e.after.reason}` : '';
    return `داده‌های شخصی یک مشتری حذف و ناشناس شد${reason}`;
  }
  if (verb === 'status_changed') {
    const from = STATUS_LABEL[String(e.before?.status)] ?? String(e.before?.status);
    const to = STATUS_LABEL[String(e.after?.status)] ?? String(e.after?.status);
    const note = typeof e.after?.decision_note === 'string' && e.after.decision_note ? ` — ${e.after.decision_note}` : '';
    return `${what} ${name}: ${from} ← ${to}${note}`.replace(/\s+/g, ' ');
  }
  if (verb === 'updated' && e.before && e.after) {
    const changed = Object.keys(e.after).filter((k) => JSON.stringify(e.after?.[k]) !== JSON.stringify(e.before?.[k]));
    const parts = changed.slice(0, 3).map((k) => {
      const f = FIELD_LABEL[k] ?? k;
      const fmt = (v: unknown) =>
        v === true ? 'روشن' : v === false ? 'خاموش' : typeof v === 'number' ? faDec(v) : String(v ?? '—');
      return `${f}: ${fmt(e.before?.[k])} ← ${fmt(e.after?.[k])}`;
    });
    return `${what} ${name} ${VERB_LABEL.updated}${parts.length ? ` (${parts.join('، ')})` : ''}`.replace(/\s+/g, ' ');
  }
  return `${what} ${name} ${VERB_LABEL[verb] ?? verb}`.replace(/\s+/g, ' ');
}
