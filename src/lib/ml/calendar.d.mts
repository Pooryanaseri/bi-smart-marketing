export const FLAG_KEYS: string[];
export const FLAG_FA: Record<string, string>;
export interface CalendarConfig { touristMonths?: number[]; paydayFromDay?: number | null; subsidyDay?: number | null }
export const DEFAULT_CALENDAR: CalendarConfig;
export function weekFlags(weekStart: string, cfg?: CalendarConfig): Record<'nowruz' | 'tourist_peak' | 'payday' | 'subsidy', number>;
