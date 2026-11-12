export function courseCorrection(s: unknown, steps: { key: string; title: string; href: string; monthly: number; once: number; minutes?: number }[], windows: { count: number; median: number | null; best: number | null }, margin?: number):
  null | { kind: 'behind' | 'thin'; gap: number; picks: { key: string; title: string; href: string; amount: number; perDay: number; minutes: number | null }[]; covered: number; rest: number; lower: number | null; margin?: number }
  | { kind: 'ahead'; projection: number; raise: number; fit: { level: string; tone: 'good' | 'warn' | 'bad'; title: string; detail: string } | null };
export function courseLine(c: ReturnType<typeof courseCorrection>): string | null;
