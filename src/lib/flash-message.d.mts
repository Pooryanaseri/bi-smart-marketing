export const GENERIC_FAILURE: string;
export const FLASH_MAX: number;
export function flashMessage(e: unknown): string;
export function encodeFlash(message: string, id: string): string;
export function decodeFlash(raw: string | undefined | null): { id: string; message: string } | null;
export function backPathFrom(referer: string | null | undefined, host: string | null | undefined): string;
