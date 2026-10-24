// A price from a JSON value or page text: a number, or a string with Persian / Arabic digits and separators.
const PERSIAN = '۰۱۲۳۴۵۶۷۸۹', ARABIC = '٠١٢٣٤٥٦٧٨٩';
export function parsePrice(v) {
  if (typeof v === 'number') return Number.isFinite(v) && v > 0 ? v : null;
  if (typeof v !== 'string') return null;
  const ascii = v.replace(/[۰-۹]/g, (d) => PERSIAN.indexOf(d)).replace(/[٠-٩]/g, (d) => ARABIC.indexOf(d)).replace(/[,٬،\s]/g, '');
  const n = /^\d+(\.\d+)?$/.test(ascii) ? Number(ascii) : NaN;
  return n > 0 ? n : null;
}

