export type Invitation = { label: string; token: string };
export function isActivationCredential(value: string): boolean;
export function activationCredential(token: string, now?: number): string | null;
export function issueActivation(label: string): Promise<{ verifier: string; invitation: Invitation }>;
