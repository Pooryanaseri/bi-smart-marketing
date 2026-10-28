export function money(v: number | string): string;
export function splitChange(week: Record<string, number | string>, usual: Record<string, number | string>): { orders: number; basket: number; margin: number } | null;
export interface WeekDrivers {
  week: { from: string; orders: number; revenue: number; net_profit: number; buyers: number; returning: number; new: number };
  usual: { from: string; to: string; orders: number; revenue: number; net_profit: number; buyers: number };
  products: { down: { name: string; week: number; usual: number; change: number }[]; up: { name: string; week: number; usual: number; change: number }[] };
}
export function whyWeek(d: WeekDrivers, neededWeek?: number | null): {
  tone: 'good' | 'bad' | 'flat' | 'none'; headline: string; goal: string | null;
  causes: { key: 'orders' | 'basket' | 'margin'; amount: number; label: string }[];
  buyers: { week: number; returning: number; new: number; usual: number };
  down: WeekDrivers['products']['down']; up: WeekDrivers['products']['up'];
  next: { text: string; link: string } | null; line: string | null;
};
