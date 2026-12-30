import Link from 'next/link';
import Evidence from '../decisions/evidence';
export const dynamic='force-dynamic';
// Keep bookmarks and the post-decision anchors working.
export default function Page(){
 return <main className="shell"><h1>پیشنهاد و اقدام</h1>
 <Link className="btn" href="/decisions">برنامه‌ها و تأییدها</Link>
 <Evidence/></main>;
}
