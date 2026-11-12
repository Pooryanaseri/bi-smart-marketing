/**
 * Server errors in one place (migration 0195): see src/lib/request-error-node.ts. Only the Node.js runtime records;
 * the import sits inside the runtime check so the edge bundle leaves the database client out.
 */
export async function onRequestError(err: unknown, request: { path?: string; method?: string }, context: { routeType?: string; routePath?: string }) {
  if (process.env.NEXT_RUNTIME === 'nodejs') {
    const { recordRequestError } = await import('./src/lib/request-error-node');
    await recordRequestError(err, request, context);
  }
}
