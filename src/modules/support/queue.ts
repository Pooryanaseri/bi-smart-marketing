export type QueueItem = {
  id: string;
  customer: string | null;
  title: string;
  href: string;
  kind: 'visit' | 'lead' | 'manual' | 'return';
  due: string;
};
export function queueGroups(rows: QueueItem[]) {
  const groups = new Map<string, QueueItem[]>(),
    seen = new Set<string>();
  const priority = { visit: 0, lead: 1, manual: 2, return: 3 };
  for (const row of [...rows].sort(
    (a, b) => priority[a.kind] - priority[b.kind] || a.due.localeCompare(b.due) || a.id.localeCompare(b.id),
  )) {
    const key = row.customer || row.kind + row.id;
    const identity = (row.kind === 'manual' ? 'lead' : row.kind) + row.id;
    if (seen.has(identity)) continue;
    seen.add(identity);
    const bucket = groups.get(key) ?? [];
    if (row.kind === 'return' && bucket.length) continue;
    bucket.push(row);
    groups.set(key, bucket);
  }
  return [...groups.values()];
}
