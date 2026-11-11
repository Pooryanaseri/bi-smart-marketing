// Persian (۰-۹) and Arabic-Indic (٠-٩) digits to Latin, for every number a person types or says. One place, so every
// form, file import and parser reads «۱۲٬۰۰۰» and «١٢» alike. The two digit blocks end in 0-9 in the low four bits.
export const FA_DIGITS = /[۰-۹٠-٩]/g;
export const latinDigit = (d) => String(d.charCodeAt(0) & 15);
export const toLatinDigits = (s) => String(s ?? '').replace(FA_DIGITS, latinDigit);

/** Latin digits (and thousands commas between them) as Persian, for text the database wrote with numbers in it. */
export const toFaDigits = (s) => String(s ?? '').replace(/(\d),(?=\d{3})/g, '$1٬').replace(/[0-9]/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);
