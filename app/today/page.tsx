import { redirect } from 'next/navigation';

/** «امروز چه کنم؟» is the home page now; old links, SMS and the installed app's shortcut land there. */
export default function TodayPage() {
  redirect('/');
}
