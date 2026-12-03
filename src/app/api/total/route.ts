import { NextResponse } from "next/server";
import { copy } from "@/lib/copy";
import { requireSession } from "@/lib/server/auth";
import { getTotalNumbers } from "@/lib/server/data";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

/**
 * Current number of tickets. The browser cannot read app_settings with the anon key, so the
 * board polls this on its re-syncs and after Realtime INSERT events on raffle_numbers.
 */
export async function GET() {
  const denied = await requireSession();
  if (denied) return denied;
  try {
    const total = await getTotalNumbers();
    return NextResponse.json({ total }, { headers: { "Cache-Control": "no-store" } });
  } catch (err) {
    console.error(err);
    return NextResponse.json({ error: copy.errors.generic }, { status: 500 });
  }
}
