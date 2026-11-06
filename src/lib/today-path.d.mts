export function todayPath(s: { owner: boolean; todayRevenue: number; planItems: number; planApproved: boolean; calls: number; waiting: number }):
  { steps: { key: string; text: string; href: string; done: boolean; note: string }[]; next: string | null };
