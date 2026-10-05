// Dev-only demo USERS created by scripts/seed.mjs (stable seed UUIDs).
// /api/dev-login stands in for Supabase Auth: it never decides the tenant
// itself — the seller_id and seller_role come from seller_members through
// public.custom_access_token_hook, exactly like a real Supabase token.
export const DEV_ACCOUNTS = {
  'negarin-owner': { userId: 'abea701e-1a91-55c0-98c6-d1e7641cd50b', label: 'مالک «پوشاک نگارین»' },
  'negarin-staff': { userId: 'abd67bcc-9706-5138-9284-ac847c8b90ca', label: 'کارمند «پوشاک نگارین»' },
  'arian-owner': { userId: '946217c4-25bd-55c5-ab7b-e72663212432', label: 'مالک «خانه و آشپزخانه آرین»' },
} as const;

export type DevAccount = keyof typeof DEV_ACCOUNTS;
