export function createOptOutToken(logId: string, secret: string): string;
export function verifyOptOutToken(token: string, secret: string): string | null;
export function renderMessage(text: string, opts: { baseUrl: string; logId: string; secret: string; linkCode?: string | null; optOutKeyword?: string | null }): string;
