export interface VerifiedClaims {
  sub: string;
  role: 'authenticated';
  seller_id: string;
  kimia_team?: true;
  session_family?: string;
  seller_role?: 'owner' | 'staff' | 'support';
  exp: number;
  iat: number;
}
export interface VerifyOptions {
  jwtSecret?: string;
  jwks?: JsonWebKey[] & { kid?: string }[];
  issuer?: string;
  allowDevIssuer?: boolean; allowDemoIssuer?: boolean;
  now?: number;
}
export const DEV_ISSUER: 'dev-login';
export const DEMO_ISSUER: 'demo-login';
export function signHs256(claims: Record<string, unknown>, secret: string, ttlSeconds?: number, now?: number): string;
export function peekExpiry(token: string): number | null;
export function verifyAccessToken(token: string, opts?: VerifyOptions): VerifiedClaims | null;
