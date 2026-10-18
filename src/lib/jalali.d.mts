export function jalaliToIso(jy: number, jm: number, jd: number): string;
export function isoToJalali(s: string): { jy: number; jm: number; jd: number };
export interface Occasion { key: string; title: string; type: 'holiday' | 'promotion' | 'seasonal' | 'other'; event_date: string; end_date: string | null }
export function occasionsForYear(jy: number): Occasion[];
