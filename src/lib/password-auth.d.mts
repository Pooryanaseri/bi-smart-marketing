export function validPassword(p: unknown): p is string;
export function hashPassword(p: string): Promise<string>;
export function verifyPassword(p: string, encoded: string | null | undefined): Promise<boolean>;
