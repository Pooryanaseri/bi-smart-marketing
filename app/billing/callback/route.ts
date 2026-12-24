// Old bookmarks and delayed callbacks must never contact a payment provider.
export function GET() {
  return new Response('پرداخت اینترنتی اشتراک در کیمیا غیرفعال است. با مدیر اپ تماس بگیرید.', {
    status: 410, headers: { 'Cache-Control': 'no-store', 'Content-Type': 'text/plain; charset=utf-8' },
  });
}
