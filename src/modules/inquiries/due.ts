import type { PoolClient } from 'pg';

// The quick action, the first-purchase queue and the acquisition balance use the same cutoff.
export const dueSource = `from public.v_acquisition_followup f
  join public.customers c on c.id=f.customer_id and c.erased_at is null
  join public.inquiries q on q.id=f.id
  left join public.products p on p.id=q.product_id
  left join public.hub_contacts h on h.inquiry_id=f.id
  where q.seller_id=app.current_seller_id() and f.pending and f.stage<>'lost' and f.due<=$1::date
  and not exists(select from public.v_valid_invoices v where v.seller_id=q.seller_id
    and v.customer_id=f.customer_id and v.status='completed' and v.purchased_at<=now())`;
const fields = `select f.id,f.customer_id,c.code,f.due::text due,
  coalesce(p.name,q.product_text,'درخواست راهنمایی') product`;
const order = ' order by f.due,f.created_at,f.id';
type Due = { id: string; customer_id: string; code: string; product: string; due: string };

export async function dueLeads(db: PoolClient, day: string) {
  return (await db.query<Due>(fields + ' ' + dueSource + order, [day])).rows;
}
export async function firstLead(db: PoolClient, day: string) {
  const { rows } = await db.query<Due & { phone: string | null; version: string }>(
    fields +
      `,
    case when c.consent_sms and not c.archived_for_marketing then c.phone end phone,
    coalesce(h.changed::text,'new') version ` +
      dueSource +
      order +
      ' limit 1',
    [day],
  );
  const r = rows[0];
  return r ? { id: r.id, code: r.code, phone: r.phone, item: r.product, version: r.version } : null;
}
