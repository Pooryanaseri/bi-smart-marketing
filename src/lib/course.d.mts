export function courseCorrection(s: unknown, steps: { key: string; title: string; href: string; monthly: number; once: number }[], windows: { count: number; median: number | null; best: number | null }):
  null | { kind: 'behind'; gap: number; picks: { key: string; title: string; href: string; amount: number }[]; covered: number; rest: number }
  | { kind: 'ahead'; projection: number; raise: number; fit: { level: string; tone: 'good' | 'warn' | 'bad'; title: string; detail: string } | null };
export function courseLine(c: ReturnType<typeof courseCorrection>): string | null;
