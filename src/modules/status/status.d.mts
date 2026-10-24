export interface JobInfo { fa: string; when: string; attempts: number; lateAfterMin: number }
export const JOBS: Record<string, JobInfo>;
export const WORKER_STALE_MIN: number;
export const CHECKS: Record<string, { why: string; alert: string; fa: string; fix: string }>;
export interface JobRow { job: string; slot: string; status: 'running' | 'succeeded' | 'failed'; attempts: number; started_at: string; finished_at: string | null; last_success_at: string | null }
export interface HealthCheck { check: string; value: number | null; status: 'ok' | 'warn' | 'critical'; threshold?: number }
export interface SystemStatus {
  worker_minutes: number | null;
  worker_stale_after?: number;
  sms_credit?: { level: 'ok' | 'warn' | 'critical' | 'unknown'; credit_toman: number | null; daily_spend_toman: number | null; days_left: number | null;
    checked_at: string | null; error: string | null; provider: string | null };
  jobs: JobRow[];
  health: { status: string; checks: HealthCheck[] };
  pending: Record<string, number>;
  books: { cheques_due?: number; acc_problems?: number };
  last_sale_at: string | null;
  messaging_enabled: boolean;
  owner_notify_enabled: boolean;
}
export type JobStateName = 'ok' | 'running' | 'retrying' | 'failed' | 'late' | 'never';
export function jobState(job: string, row: JobRow | undefined, now: Date): { state: JobStateName; text: string };
export function overall(status: SystemStatus, now: Date): { level: 'success' | 'warning' | 'danger'; title: string; text: string };
