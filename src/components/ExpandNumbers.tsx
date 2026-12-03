"use client";

import { useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import { copy } from "@/lib/copy";
import { EXPAND_STEP, MAX_TOTAL_NUMBERS } from "@/lib/raffle-config";
import { useToast } from "./Toast";

/**
 * Discreet "Agregar números" link for the Resumen page. Opens a panel that asks for the admin
 * PIN and adds EXPAND_STEP numbers. The total the person saw is sent as expectedTotal, so a
 * double tap or two people adding at once can only add once.
 */
export function ExpandNumbers({ total }: { total: number }) {
  const toast = useToast();
  const router = useRouter();
  const [current, setCurrent] = useState(total);
  const [seenTotal, setSeenTotal] = useState(total);
  const [open, setOpen] = useState(false);
  const [pin, setPin] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const inFlight = useRef(false);
  const pinRef = useRef<HTMLInputElement>(null);

  // A newer total from the server (router.refresh) wins over the local one.
  if (total !== seenTotal) {
    setSeenTotal(total);
    setCurrent(total);
  }

  useEffect(() => {
    if (open) pinRef.current?.focus();
  }, [open]);

  const next = current + EXPAND_STEP;
  const atMax = next > MAX_TOTAL_NUMBERS;

  function close() {
    if (inFlight.current) return;
    setOpen(false);
    setPin("");
    setError(null);
  }

  async function submit(e: React.FormEvent) {
    e.preventDefault();
    if (inFlight.current) return; // the disabled button also blocks this; belt and braces
    if (!pin.trim()) return setError(copy.expand.pinRequired);
    inFlight.current = true;
    setBusy(true);
    setError(null);
    try {
      const res = await fetch("/api/admin/expand", {
        method: "POST",
        cache: "no-store",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ pin, expectedTotal: current }),
      });
      if (res.status === 401) return window.location.replace("/login");
      const data = await res.json().catch(() => ({}));
      if (res.ok) {
        setCurrent(data.newTotal);
        setOpen(false);
        setPin("");
        toast(copy.expand.success(EXPAND_STEP, data.newTotal), "success");
        router.refresh();
        return;
      }
      if (typeof data.total === "number") {
        // stale_total or max_reached: show the real total so the person can check it.
        setCurrent(data.total);
        router.refresh();
      }
      if (data.code === "wrong_pin") setPin("");
      setError(data.error ?? copy.errors.generic);
    } catch {
      setError(copy.errors.network);
    } finally {
      inFlight.current = false;
      setBusy(false);
    }
  }

  if (!open) {
    return (
      <div className="mt-3">
        {atMax ? (
          <button
            type="button"
            disabled
            className="cursor-not-allowed text-xs font-bold text-ink-soft/70"
          >
            {copy.expand.link}: {copy.expand.maxLink}
          </button>
        ) : (
          <button
            type="button"
            onClick={() => setOpen(true)}
            className="text-xs font-bold text-ink-soft underline underline-offset-2"
          >
            {copy.expand.link}
          </button>
        )}
      </div>
    );
  }

  return (
    <form
      onSubmit={submit}
      onKeyDown={(e) => e.key === "Escape" && close()}
      className="mt-4 space-y-3 rounded-xl border-2 border-cream-200 bg-white p-4 text-left"
      noValidate
    >
      <p className="text-lg font-black text-pine-800">{copy.expand.title(EXPAND_STEP)}</p>
      <p className="text-sm font-semibold text-ink">
        {atMax ? copy.expand.maxReached : copy.expand.body(current, next)}
      </p>
      <div>
        <label htmlFor="admin-pin" className="block text-sm font-extrabold">
          {copy.expand.pinLabel}
        </label>
        <input
          ref={pinRef}
          id="admin-pin"
          type="password"
          inputMode="numeric"
          autoComplete="off"
          maxLength={8}
          value={pin}
          onChange={(e) => {
            setPin(e.target.value.replace(/\D/g, ""));
            setError(null);
          }}
          aria-invalid={!!error}
          aria-describedby={error ? "admin-pin-error" : undefined}
          disabled={busy}
          className={`mt-1 w-full rounded-xl border-2 bg-white px-3 py-2.5 text-lg font-bold tracking-[0.3em] outline-none focus:border-pine-700 ${
            error ? "border-berry-600" : "border-cream-200"
          }`}
        />
      </div>
      {error && (
        <p id="admin-pin-error" role="alert" className="text-sm font-bold text-berry-700">
          {error}
        </p>
      )}
      <div className="flex gap-2">
        <button
          type="button"
          onClick={close}
          disabled={busy}
          className="flex-1 rounded-xl border-2 border-cream-200 bg-white py-2.5 font-extrabold text-ink-soft disabled:opacity-60"
        >
          {copy.expand.cancel}
        </button>
        <button
          type="submit"
          disabled={busy || atMax}
          className="flex-1 rounded-xl bg-berry-600 py-2.5 font-extrabold text-cream-100 shadow-[0_3px_0_var(--color-berry-700)] disabled:opacity-60"
        >
          {busy ? copy.expand.confirming : copy.expand.confirm}
        </button>
      </div>
    </form>
  );
}
