import { Panel } from '../../diagnosis-ui/panel';
export const dynamic = 'force-dynamic';
export default async function Page({
  searchParams,
}: {
  searchParams: Promise<{ review?: string; store?: string; saved?: string }>;
}) {
  const { review, store, saved } = await searchParams;
  return <Panel review={review} coach={true} store={store} saved={saved} />;
}
