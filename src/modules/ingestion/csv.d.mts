export type ImportKind = 'customers' | 'products' | 'invoices';
export function parseCsv(text: string): string[][];
export function csvToImportRows(kind: ImportKind, text: string): { rows: Record<string, unknown>[]; unknownColumns: string[] };
export const MAX_ROWS: number;
export const TEMPLATES: Record<ImportKind, string>;
