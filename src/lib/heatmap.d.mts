export const DAYS_FA: string[];
export interface HeatCell { day: number; hour: number; invoices: number; revenue: number; profit: number; level: number }
export function heatmap(data: { weeks: number | string; cells: { day: number; hour: number; invoices: number; revenue: number | string; net_profit: number | string }[] }): {
  hours: number[]; grid: HeatCell[][]; best: HeatCell[]; quiet: HeatCell[]; topShare: number | null; weeks: number; total: number;
};
