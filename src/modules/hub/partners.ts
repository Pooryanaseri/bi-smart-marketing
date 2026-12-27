import { match } from './guide.ts';
import type { PoolClient } from 'pg';
export type Profile = {
  seller_id: string;
  label: string;
  trade: string;
  city: string;
  wanted: string;
  visible: boolean;
  audience: string;
  capacity: number | null;
  lat: string | null;
  lng: string | null;
};
type RecordRow = {
  peer: string;
  people: number;
  buyers: number;
  profit: number;
  commission: number;
  paid: number;
  settlement: string | null;
  measured: boolean;
};
const words = (s: string) =>
  new Set(
    s
      .toLowerCase()
      .replace(/ي/g, 'ی')
      .replace(/ك/g, 'ک')
      .split(/[\s،,‌]+/)
      .filter((x) => x.length > 1),
  );
export function complement(a: string, b: string) {
  const groups = [
    [/طلا|جواهر|مزون|آتلیه|تالار|آرایشگاه|گل.فروش/, /طلا|جواهر|مزون|آتلیه|تالار|آرایشگاه|گل.فروش/],
    [
      /املاک|کابینت|معمار|مبل|دکور|پرده|فرش|اسباب|لوازم خانگی/,
      /املاک|کابینت|معمار|مبل|دکور|پرده|فرش|اسباب|لوازم خانگی/,
    ],
    [/خودرو|ماشین/, /بیمه|لوازم یدکی|خدمات خودرو/],
  ];
  return (
    a.trim() !== b.trim() && groups.some(([x, y]) => (x.test(a) && y.test(b)) || (x.test(b) && y.test(a)))
  );
}
export function partnership(a: Profile, b: Profile, history: RecordRow[]) {
  const rows = history.filter((x) => x.peer === b.seller_id),
    measured = rows.filter((x) => x.measured);
  const people = measured.reduce((n, x) => n + x.people, 0),
    buyers = measured.reduce((n, x) => n + x.buyers, 0);
  const profit = measured.reduce((n, x) => n + x.profit - x.commission, 0);
  const unsettled = rows.filter((x) => x.settlement === 'late').length,
    settled = rows.filter((x) => x.settlement === 'paid').length;
  const overlap = [...words(a.audience)].filter((w) => words(b.audience).has(w));
  const rad = Math.PI / 180;
  const distance = [a.lat, a.lng, b.lat, b.lng].some((x) => x == null)
    ? null
    : Math.round(
        12742 *
          Math.asin(
            Math.min(
              1,
              Math.sqrt(
                Math.sin(((Number(a.lat) - Number(b.lat)) * rad) / 2) ** 2 +
                  Math.cos(Number(a.lat) * rad) *
                    Math.cos(Number(b.lat) * rad) *
                    Math.sin(((Number(a.lng) - Number(b.lng)) * rad) / 2) ** 2,
              ),
            ),
          ),
      );
  const capacity = a.capacity == null || b.capacity == null ? null : Math.min(a.capacity, b.capacity);
  const score =
    (complement(a.trade, b.trade) && !unsettled && capacity !== 0 && profit >= 0 ? 8 : 0) +
    match(a, b) * 6 +
    Math.min(15, overlap.length * 5) +
    (distance == null ? 0 : distance <= 5 ? 10 : distance <= 30 ? 5 : 0) +
    (capacity == null ? 0 : capacity === 0 ? -30 : Math.min(10, Math.round(Math.sqrt(capacity)))) +
    (people >= 10 ? Math.round((15 * buyers) / people) + (profit > 0 ? 10 : profit < 0 ? -10 : 0) : 0) +
    (unsettled ? -40 : Math.min(10, settled * 5));
  return {
    ...b,
    score,
    capacityJoint: capacity,
    overlap,
    distance,
    people,
    buyers,
    profit,
    unsettled,
    settled,
  };
}
export async function partners(db: PoolClient, id: string) {
  const directory = (await db.query<Profile>('select * from public.hub_directory')).rows;
  const mine = directory.find((x) => x.seller_id === id);
  // Only the issuing store sees its own accounting. The referrer records its settlement experience.
  const history = (
    await db.query<RecordRow>(`select case when d.partner=app.current_seller_id() then d.seller_id else d.partner end peer,
 (m.id is not null) measured,m.people,m.buyers,m.net_profit profit,m.commission,m.paid,d.settlement
 from public.hub_deals d left join jsonb_to_recordset(public.partner_report()) as m(id uuid,people int,buyers int,net_profit float8,commission float8,paid float8)
 on m.id=d.link and d.partner=app.current_seller_id() where d.link is not null`)
  ).rows;
  const others = mine?.visible
    ? directory
        .filter((x) => x.visible && x.seller_id !== id)
        .map((x) => partnership(mine, x, history))
        .sort((a, b) => b.score - a.score || a.label.localeCompare(b.label, 'fa'))
    : [];
  return { mine, others };
}
