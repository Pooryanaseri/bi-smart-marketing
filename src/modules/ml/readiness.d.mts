export function modelReadiness(rows: { status: string; version: string; training: Record<string, unknown>; metrics: Record<string, unknown> }[],
  kind: 'logistic' | 'linear_log' | 'uplift'): { state: 'active' | 'waiting_data' | 'rules_better' | 'not_trained'; progress: { label: string; have: number; need: number }[] };
export const READINESS_FA: Record<'active' | 'waiting_data' | 'rules_better' | 'not_trained', string>;
