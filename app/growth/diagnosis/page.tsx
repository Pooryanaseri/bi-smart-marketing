import { Panel } from '../../diagnosis-ui/panel';
export const dynamic = 'force-dynamic';
export default async function Page({
  searchParams,
}: {
  searchParams: Promise<{ review?: string; store?: string; saved?: string }>;
}) {
  const { store, saved, review } = await searchParams;
  return <Panel coach={false} review={review} store={store} saved={saved} />;
}
