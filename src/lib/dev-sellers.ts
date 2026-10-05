// Dev-only demo tenants created by scripts/seed.mjs (stable seed UUIDs).
// Used by /api/dev-login, a stand-in for a real auth server — the client picks
// a demo account, the SERVER decides which seller_id goes into the signed JWT.
export const DEV_SELLERS = {
  negarin: { sellerId: '9897694b-1a9e-5c2c-a208-c7aa072f79e2', label: 'پوشاک نگارین' },
  arian: { sellerId: 'fa22ac52-22dd-56d9-b635-3702a83bebed', label: 'خانه و آشپزخانه آرین' },
} as const;
