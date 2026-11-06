// The fields of a purchases / expenses file and their Persian names (shared by the server converter and the browser wizard).
export const BOOK_FIELDS = {
  purchase: ['date', 'invoice', 'supplier', 'product', 'sku', 'quantity', 'unit_cost', 'line_total', 'discount', 'tax'],
  expense: ['date', 'title', 'amount', 'note'],
};
export const BOOK_FIELD_FA = {
  date: 'تاریخ', invoice: 'شماره فاکتور خرید', supplier: 'تأمین‌کننده', product: 'نام کالا', sku: 'کد کالا', quantity: 'تعداد',
  unit_cost: 'قیمت خرید واحد (فی)', line_total: 'مبلغ ردیف', discount: 'تخفیف', tax: 'مالیات و عوارض', title: 'عنوان یا سرفصل هزینه',
  amount: 'مبلغ', note: 'توضیح',
};
