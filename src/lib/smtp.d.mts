export function parseSmtpUrl(raw: string): { host: string; port: number; implicitTls: boolean; user: string; pass: string };
export function buildMessage(m: { from: string; to: string; subject: string; text: string; now?: Date; id?: string }): string;
export function sendMail(m: { url: string; from: string; to: string; subject: string; text: string; hostname?: string }): Promise<{ ok: boolean; error?: string }>;
