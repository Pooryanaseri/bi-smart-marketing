export interface SmsParts { encoding: 'GSM-7' | 'UCS-2'; chars: number; parts: number; perPart: number }
export function smsParts(text: string): SmsParts;
export function sentText(message: string, baseUrl?: string, withLink?: boolean): string;
export function optOutKeyword(env?: Record<string, string | undefined>): string | null;
