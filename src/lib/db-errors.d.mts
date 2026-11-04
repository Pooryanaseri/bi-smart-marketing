export type DbErrorKind = 'unset' | 'privileged' | 'password' | 'pooler_user' | 'role' | 'url' | 'ssl' | 'host' | 'unreachable' | 'schema' | 'busy' | 'other';
export function dbErrorKind(e: unknown): DbErrorKind;
export function sslFromEnv(env?: Record<string, string | undefined>): { ca: string; rejectUnauthorized: true } | undefined;
export function pgConnection(connectionString: string, env?: Record<string, string | undefined>): { connectionString: string; ssl?: { ca: string; rejectUnauthorized: true } };
