import { Desk } from '../care/desk';
export default async function Page({ searchParams }: { searchParams: Promise<{ saved?: string }> }) {
  return <Desk monitor={false} saved={(await searchParams).saved === '1'} />;
}
