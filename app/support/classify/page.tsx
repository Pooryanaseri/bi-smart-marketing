import Classification, { type Query } from '../../classification';
export default async function Page({ searchParams }: { searchParams: Promise<Query> }) {
  return <Classification section="/support" query={await searchParams} />;
}
