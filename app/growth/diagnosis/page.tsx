import { Panel } from '../../diagnosis-ui/panel';
export const dynamic = 'force-dynamic';
export default async function Page({
  searchParams,
}: {
  searchParams: Promise<{ store?: string; saved?: string }>;
}) {
  const { store, saved } = await searchParams;
  return <Panel coach={false} store={store} saved={saved} />;
}
