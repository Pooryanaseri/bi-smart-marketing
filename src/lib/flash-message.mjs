// What a failed form action tells the user (src/lib/flash.ts). Pure, so it is unit-tested.
export const GENERIC_FAILURE = 'این کار انجام نشد. دوباره تلاش کنید؛ اگر تکرار شد، به پشتیبانی خبر دهید.';
export const FLASH_MAX = 300;

const persian = (m) => typeof m === 'string' && /[؀-ۿ]/.test(m);

/**
 * - an Error our own action code threw (plain Error, no SQLSTATE) in Persian: its message;
 * - an error our SQL raises on purpose (RAISE) in Persian: its message, which is meant for the user;
 * - a refused permission (42501): a fixed sentence;
 * - anything else (a bug, a constraint, an overflow, a dropped connection): a fixed sentence.
 */
export function flashMessage(e) {
  const err = e ?? {};
  if (err.routine === 'exec_stmt_raise' && /^برای (مالک|حساب|مربی|پشتیبان) جدید رمز اولیه تعیین کنید/.test(err.message)) {
    return 'این حساب هنوز رمز ندارد. گزینه حساب دارای رمز را بردارید تا پیوند فعال‌سازی ساخته شود.';
  }
  if (err.routine === 'exec_stmt_raise' && persian(err.message)) return err.message;
  if (err.code === '42501') return 'اجازه این کار را ندارید.';
  if (e instanceof Error && e.constructor === Error && !err.code && persian(e.message)) return e.message;
  return GENERIC_FAILURE;
}

/** The cookie value for one notice: a fresh id (so the same mistake twice shows again) and the text. */
export const encodeFlash = (message, id) => `${id}.${encodeURIComponent(String(message).slice(0, FLASH_MAX))}`;

export function decodeFlash(raw) {
  const dot = typeof raw === 'string' ? raw.indexOf('.') : -1;
  if (dot < 1) return null;
  try {
    const message = decodeURIComponent(raw.slice(dot + 1)).slice(0, FLASH_MAX);
    return message ? { id: raw.slice(0, dot), message } : null;
  } catch {
    return null;
  }
}

/** Where to go back to: the referring page on this host (path and query only), else the dashboard. */
export function backPathFrom(referer, host) {
  if (!referer) return '/';
  try {
    const u = new URL(referer);
    if (!host || u.host !== host || u.pathname.startsWith('//')) return '/';
    return u.pathname + u.search;
  } catch {
    return '/';
  }
}
