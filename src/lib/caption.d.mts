export const TONES: Record<'friendly' | 'simple' | 'formal', string>;
export function buildCaption(p: { name: string; price: number; category?: string | null; buyers30?: number; onHand?: number | null },
  o: { store: string; tone: string; slot?: { day: number; hour: number } | null }): {
  caption: string | null; hashtags: string[]; facts: string[]; when: { text: string; why: string } | null;
};
