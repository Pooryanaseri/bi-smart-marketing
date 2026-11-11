export const KINDS: string[];
export function codeOf(id: string): string;
export function decisionIntent(text: string): null | { kind: 'list' } | { kind: 'decide'; approve: boolean; code: string };
export function decisionsText(items: { id: string; title: string; summary?: string; expectedProfit: number | null }[], store: string): string;
export function decisionsKeyboard(items: { id: string }[]): unknown;
export function decidedText(item: { title: string }, approve: boolean): string;
