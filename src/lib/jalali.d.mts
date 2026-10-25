export function jalaliToIso(jy: number, jm: number, jd: number): string;
export function isoToJalali(s: string): { jy: number; jm: number; jd: number };
export interface Occasion { key: string; title: string; type: 'holiday' | 'promotion' | 'seasonal' | 'other'; event_date: string; end_date: string | null; approximate?: boolean }
export function occasionsForYear(jy: number): Occasion[];
export function hijriOf(iso: string): { hm: number; hd: number };
export function lunarOccasionsForYear(jy: number): Occasion[];
export function allOccasionsForYear(jy: number): Occasion[];
export function jalaliMonthRange(y?: number, m?: number, now?: Date): { y: number; m: number; from: string; to: string };
