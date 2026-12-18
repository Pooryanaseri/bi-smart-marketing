import type { WeekDrivers } from './whyweek.mjs';
import type { Plan, Profile, Past } from '../modules/coaching';
export const tracks: Record<string, [string, string, string, string, string]>;
export const sectors: Record<string, [string, string]>;
export const barriers: Record<string, [string, string]>;
export const periods: Record<string, [string, number]>;
export const decisions: Record<string, string>;
export const levels: string[];
export function plusDays(day: string, n: number): string;
export function diagnose(data: WeekDrivers, stock?: number): { key: string; why: string };
export function coachingPlan(
  d: { key: string },
  p: Profile,
  h: Past[],
): { choice: string; limit: number; repeated?: string; adapted: boolean; tip: string };
export function reflection(a: Plan, today: string): string;
export function nextStep(a: Plan | null, today: string): string;
export function readFields(form: FormData): {
  text: (k: string, max?: number, min?: number) => string;
  integer: (k: string, min: number, max: number) => number;
  key: (k: string, options: object) => string;
};
