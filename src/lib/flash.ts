import 'server-only';
import { cookies, headers } from 'next/headers';
import { redirect, unstable_rethrow } from 'next/navigation';
import { backPathFrom, decodeFlash, encodeFlash, flashMessage, GENERIC_FAILURE } from './flash-message.mjs';

/**
 * A form action that fails must not end on the framework's error page: the owner would lose the page
 * and read nothing useful. guarded() turns a failure into a one-line notice (a short-lived cookie the
 * frame shows once, app/flash-notice.tsx) and returns to the page the form was on. What the notice
 * says is decided in flash-message.mjs; details of an unexpected failure go to the log only.
 */
export const FLASH_COOKIE = 'bi_flash';
export { flashMessage };

/** The notice this request carries, if any (the layout reads it; the client clears it). */
export async function readFlash(): Promise<{ id: string; message: string } | null> {
  return decodeFlash((await cookies()).get(FLASH_COOKIE)?.value);
}

export async function guarded<T>(fn: () => Promise<T>): Promise<T> {
  try {
    return await fn();
  } catch (e) {
    unstable_rethrow(e);                                     // redirect() / notFound() are not failures
    const message = flashMessage(e);
    if (message === GENERIC_FAILURE) {
      const err = e as { code?: string; name?: string; message?: string };
      console.error(`action failed: ${err?.code ?? err?.name ?? 'error'}${process.env.NODE_ENV !== 'production' ? ` ${err?.message}` : ''}`);
    }
    const id = `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
    (await cookies()).set(FLASH_COOKIE, encodeFlash(message, id), {
      path: '/', maxAge: 60, sameSite: 'lax', secure: process.env.NODE_ENV === 'production',
    });
    const h = await headers();
    redirect(backPathFrom(h.get('referer'), h.get('x-forwarded-host') ?? h.get('host')));
  }
}
