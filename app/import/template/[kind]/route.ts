import { NextResponse } from 'next/server';
import { TEMPLATES, type ImportKind } from '@/modules/ingestion/csv.mjs';

// Sample CSV for each import kind (UTF-8 with BOM so Excel shows Persian correctly).
export async function GET(_req: Request, { params }: { params: Promise<{ kind: string }> }) {
  const { kind } = await params;
  if (!Object.prototype.hasOwnProperty.call(TEMPLATES, kind)) return NextResponse.json({ error: 'unknown kind' }, { status: 404 });
  return new NextResponse('﻿' + TEMPLATES[kind as ImportKind], {
    headers: { 'content-type': 'text/csv; charset=utf-8', 'content-disposition': `attachment; filename="${kind}-template.csv"` },
  });
}
