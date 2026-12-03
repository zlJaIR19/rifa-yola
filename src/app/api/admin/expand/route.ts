import { NextResponse, type NextRequest } from "next/server";
import bcrypt from "bcryptjs";
import { copy } from "@/lib/copy";
import { EXPAND_STEP, MAX_TOTAL_NUMBERS } from "@/lib/raffle-config";
import { requireSession } from "@/lib/server/auth";
import { adminRetryAfterMinutes, clearFailures, ipKey, recordFailure } from "@/lib/server/rate-limit";
import { supabaseAdmin } from "@/lib/server/supabase-admin";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const noStore = { "Cache-Control": "no-store" };

type ExpandResult = {
  ok: boolean;
  error?: string;
  total?: number;
  old_total?: number;
  new_total?: number;
};

function json(body: Record<string, unknown>, status = 200) {
  return NextResponse.json(body, { status, headers: noStore });
}

/**
 * Add EXPAND_STEP numbers. Requires a valid session AND the admin PIN (ADMIN_PIN_HASH).
 * Body: { pin: string, expectedTotal: number }. expectedTotal is the total the person saw, so a
 * double tap or two people adding at once adds only once (the second gets 409 stale_total).
 * The PIN and the hash are never logged or returned.
 */
export async function POST(req: NextRequest) {
  const denied = await requireSession();
  if (denied) return denied;

  let body: { pin?: unknown; expectedTotal?: unknown } = {};
  try {
    body = await req.json();
  } catch {
    // validated below
  }
  const pin = typeof body.pin === "string" ? body.pin.trim().slice(0, 72) : "";
  const expectedTotal = body.expectedTotal;
  if (
    typeof expectedTotal !== "number" ||
    !Number.isInteger(expectedTotal) ||
    expectedTotal < 1 ||
    expectedTotal > MAX_TOTAL_NUMBERS
  ) {
    return json({ error: copy.errors.generic }, 400);
  }
  if (!pin) return json({ error: copy.expand.pinRequired, code: "pin_required" }, 400);

  const adminHash = process.env.ADMIN_PIN_HASH;
  if (!adminHash) {
    console.error("ADMIN_PIN_HASH is not set");
    return json({ error: copy.errors.generic }, 500);
  }

  const key = ipKey(req.headers, "admin");
  try {
    const minutes = await adminRetryAfterMinutes(key);
    if (minutes !== null) {
      return json({ error: copy.expand.tooManyAttempts(minutes), code: "rate_limited", retryAfterMinutes: minutes }, 429);
    }
  } catch (err) {
    console.error("admin rate limit check failed", err);
    return json({ error: copy.errors.generic }, 500);
  }

  let pinOk = await bcrypt.compare(pin, adminHash);
  // The login PIN must never work as the admin PIN, even if both were set to the same value.
  const loginHash = process.env.APP_PIN_HASH;
  if (pinOk && loginHash && (await bcrypt.compare(pin, loginHash))) {
    console.error("ADMIN_PIN_HASH accepts the login PIN. Set a different admin PIN.");
    pinOk = false;
  }

  if (!pinOk) {
    try {
      await recordFailure(key);
    } catch (err) {
      console.error("record admin failure failed", err);
    }
    // 403, not 401: the session is still valid, so the client must not redirect to /login.
    return json({ error: copy.expand.wrongPin, code: "wrong_pin" }, 403);
  }
  await clearFailures(key).catch(() => undefined);

  const { data, error } = await supabaseAdmin().rpc("expand_numbers", {
    p_expected_total: expectedTotal,
    p_amount: EXPAND_STEP,
  });
  if (error) {
    console.error("expand_numbers", error);
    return json({ error: copy.errors.generic }, 500);
  }
  const result = data as ExpandResult;
  if (result.ok) {
    return json({ oldTotal: result.old_total, newTotal: result.new_total });
  }
  switch (result.error) {
    case "stale_total":
      return json({ error: copy.expand.stale, code: "stale_total", total: result.total }, 409);
    case "max_reached":
      return json({ error: copy.expand.maxReached, code: "max_reached", total: result.total }, 409);
    default:
      console.error("expand_numbers returned", result.error);
      return json({ error: copy.errors.generic }, 500);
  }
}
