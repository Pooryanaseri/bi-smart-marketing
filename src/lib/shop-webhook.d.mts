type HeaderGetter = { get(name: string): string | null };
export function shopWebhookSecret(masterKey: string | undefined, integrationId: string, version: number): string;
export function verifyShopSignature(kind: string, rawBody: string, headers: HeaderGetter, secret: string): boolean;
export function deliveryId(kind: string, rawBody: string, headers: HeaderGetter): string;
