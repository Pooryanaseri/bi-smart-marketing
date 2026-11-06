export function actionEffects(x: { kinds: { kind: string; label: string; measured: number; profit: number }[];
  messages: { count: number; buyers: number; net_profit: number }; goal: number | null }):
  null | { headline: string; best: string | null; worst: string | null; messages: string | null; pct: number | null };
