import type { PoolClient } from 'pg';

/** The owner's own wording per kind of message (migration 0159); without it, the app's wording. */
export interface MessageTemplate { msg_type: string; step: number; needs_product: boolean; app_text: string | null; own_text: string | null; updated_at: string | null }

export async function listMessageTemplates(db: PoolClient): Promise<MessageTemplate[]> {
  return (await db.query('SELECT * FROM public.message_templates_list()')).rows;
}

/** Owner only (the function checks): the new text, or back to the app's wording with an empty one. */
export async function setMessageTemplate(db: PoolClient, type: string, step: number, body: string): Promise<string | null> {
  return (await db.query('SELECT public.set_message_template($1, $2, $3) AS r', [type, step, body])).rows[0].r;
}

/** The store's own personal message (calls card), if the owner wrote one. */
export async function getOwnTemplate(db: PoolClient, type: string, step = 0): Promise<string | null> {
  return (await db.query('SELECT body FROM public.message_templates WHERE msg_type = $1 AND step = $2', [type, step])).rows[0]?.body ?? null;
}
