import { execFile } from 'node:child_process';
import sharp from 'sharp';
import { extractMarketText } from '@/lib/market-text.mjs';

let busy = false;
export async function readOffer(file: FormDataEntryValue|null) {
  if (process.env.KIMIA_MARKET_OCR !== 'true') throw Error('خواندن عکس روی سرور فعال نیست.');
  if (!file || typeof file==='string' || !file.size || file.size>4*1024*1024)
    throw Error('یک تصویر با حجم حداکثر چهار مگابایت انتخاب کنید.');
  if (busy) throw Error('در حال خواندن تصویر دیگری هستیم. دوباره تلاش کنید.');
  busy=true;
  try {
    const bytes=Buffer.from(await file.arrayBuffer());
    if (!bytes.subarray(0,8).equals(Buffer.from('89504e470d0a1a0a','hex')) && bytes.readUInt16BE(0)!==0xffd8)
      throw Error('تصویر معتبر نیست.');
    const input=await sharp(bytes,{limitInputPixels:16000000}).rotate()
      .resize({width:2000,height:2400,fit:'inside',withoutEnlargement:true}).greyscale().png().toBuffer();
    const text=await new Promise<string>((resolve,reject)=>{
      const child=execFile('tesseract',['stdin','stdout','-l','fas+eng','--psm','6'],
        {timeout:15000,maxBuffer:128000,env:{NODE_ENV:process.env.NODE_ENV,PATH:process.env.PATH,OMP_THREAD_LIMIT:'1'}},
        (err,out)=>err?reject(err):resolve(out));
      child.stdin?.on('error',reject);
      child.stdin?.end(input);
    });
    return extractMarketText(text);
  } catch { throw Error('خواندن تصویر ممکن نشد. عکس واضح با قالب PNG یا JPEG و تنظیمات سرور را بررسی کنید.'); }
  finally {busy=false;}
}
