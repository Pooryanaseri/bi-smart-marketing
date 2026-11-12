export function maskMessage(message: unknown): string;
export function errorRecord(err: unknown, request: { method?: string; path?: string } | null, context: { routeType?: string; routePath?: string } | null):
  { fingerprint: string; kind: 'page' | 'action' | 'route' | 'other'; route: string; message: string; digest: string | null; method: string };
export function errorsAlertLine(r: { errors: number; kinds: number; top?: { route: string; message: string; count: number }[] } | null): string | null;
