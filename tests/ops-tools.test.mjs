// The operator's tools: db:slow's report lines.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { slowLines } from '../scripts/db-slow.mjs';

test('db:slow: mean, calls, total and the query on one line', () => {
  const [l] = slowLines([{ mean_ms: 812.345, calls: 42, total_s: 34.1, query: 'SELECT public.goal_plan($1::date,\n   $2::jsonb)' }]);
  assert.match(l, /^\s+812\.3 ms\s+42 calls\s+34\.1 s  SELECT public\.goal_plan\(\$1::date, \$2::jsonb\)$/);
});
