import "server-only";
import { createHash } from "node:crypto";
import { supabaseAdmin } from "./supabase-admin";

// Login: 10 wrong attempts per IP in 15 minutes.
export const MAX_FAILURES = 10;
export const WINDOW_MINUTES = 15;

// Admin PIN (adding numbers): 5 wrong attempts per IP in 15 minutes.
export const ADMIN_MAX_FAILURES = 5;
export const ADMIN_WINDOW_MINUTES = 15;

/**
 * Hash of the client IP (never store the raw IP). The admin scope gets a different key, so
 * wrong admin PINs and wrong login PINs are counted separately in login_failures.
 * The login key format is unchanged, so existing records keep counting.
 */
export function ipKey(headers: Headers, scope: "login" | "admin" = "login"): string {
  const forwarded = headers.get("x-forwarded-for")?.split(",")[0]?.trim();
  const ip = forwarded || headers.get("x-real-ip") || "unknown";
  const prefix = scope === "admin" ? "admin:" : "";
  return createHash("sha256")
    .update(`${process.env.SESSION_SECRET ?? ""}:${prefix}${ip}`)
    .digest("hex");
}

export async function isRateLimited(key: string): Promise<boolean> {
  const { data, error } = await supabaseAdmin().rpc("login_rate_limited", {
    p_ip_key: key,
    p_max_failures: MAX_FAILURES,
    p_window_minutes: WINDOW_MINUTES,
  });
  if (error) throw error;
  return data === true;
}

/**
 * Admin PIN limit. Returns null when allowed, or the whole minutes until the next attempt is
 * allowed (at least 1). Only this IP is limited; the shared account is never locked.
 */
export async function adminRetryAfterMinutes(key: string): Promise<number | null> {
  const since = new Date(Date.now() - ADMIN_WINDOW_MINUTES * 60_000).toISOString();
  const { data, error } = await supabaseAdmin()
    .from("login_failures")
    .select("created_at")
    .eq("ip_key", key)
    .gt("created_at", since)
    .order("created_at", { ascending: true });
  if (error) throw error;
  const times = (data ?? []).map((r) => Date.parse(r.created_at)).filter((t) => !Number.isNaN(t));
  if (times.length < ADMIN_MAX_FAILURES) return null;
  // Allowed again once the count in the window drops below the limit.
  const unlockAt = times[times.length - ADMIN_MAX_FAILURES] + ADMIN_WINDOW_MINUTES * 60_000;
  return Math.max(1, Math.ceil((unlockAt - Date.now()) / 60_000));
}

export async function recordFailure(key: string): Promise<void> {
  const { error } = await supabaseAdmin().rpc("record_login_failure", { p_ip_key: key });
  if (error) throw error;
}

export async function clearFailures(key: string): Promise<void> {
  await supabaseAdmin().rpc("clear_login_failures", { p_ip_key: key });
}
