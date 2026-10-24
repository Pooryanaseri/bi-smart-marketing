export function parseBaleUpdate(update: unknown):
  { kind: 'start'; chatId: string; code: string } | { kind: 'stop'; chatId: string } | { kind: 'ignore'; chatId: string | null };
export function baleInviteLink(code: string, env?: Record<string, string | undefined>): string | null;
export function baleEnabled(env?: Record<string, string | undefined>): boolean;
export function baleProvider(o: { token: string; fetchImpl?: typeof fetch; baseUrl?: string }): {
  name: 'bale'; send(m: { chatId: string; text: string }): Promise<{ ok: boolean; providerMessageId?: string; error?: string }>;
};
