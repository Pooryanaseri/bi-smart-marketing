export interface AuthConfig { url: string; anonKey: string; issuer: string }
export type SessionResult =
  | { ok: true; accessToken: string; refreshToken: string; expiresIn: number }
  | { ok: false; status: number; error: string };
export function authConfigFromEnv(env?: Record<string, string | undefined>): AuthConfig | null;
export function sendCode(cfg: AuthConfig, email: string): Promise<{ ok: boolean; status: number; rateLimited: boolean }>;
export function verifyCode(cfg: AuthConfig, email: string, code: string): Promise<SessionResult>;
export function refresh(cfg: AuthConfig, refreshToken: string): Promise<SessionResult>;
export function logout(cfg: AuthConfig, accessToken: string): Promise<{ ok: boolean }>;
export function jwks(cfg: AuthConfig, opts?: { forKid?: string }): Promise<(JsonWebKey & { kid?: string })[]>;
