import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';

export default async function SignupPage() {
  redirect((await getSessionClaims('/signup')) ? '/' : '/login');
}
