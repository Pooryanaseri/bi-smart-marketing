export const MONTHS: number[];
export function gatewayName(env?: Record<string, string | undefined>): 'zarinpal' | 'sandbox' | null;
export interface Gateway {
  name: 'zarinpal' | 'sandbox';
  request(amountRial: number, description: string, callbackUrl: string): Promise<{ ok: true; authority: string; payUrl: string } | { ok: false; error: string }>;
  verify(authority: string, amountRial: number): Promise<{ ok: true; refId: string } | { ok: false; error: string; retry?: boolean }>;
}
export function gatewayFromEnv(env?: Record<string, string | undefined>, fetchImpl?: typeof fetch): Gateway | null;
export function zarinpal(o: { merchantId: string; baseUrl?: string; fetchImpl?: typeof fetch }): Gateway;
export function daysLeft(iso: string | null | undefined, now?: Date): number;
