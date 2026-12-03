# Rifa Navideña (Yoli Manualidades)

A mobile-first web app where sellers record, in real time, which raffle numbers (001 to 200 today, up to 500) are sold, to whom and by whom. Built with Next.js (App Router), TypeScript, Tailwind CSS v4 and Supabase (Postgres + Realtime). Deployed on Vercel.

All code is in English. Every user-facing string is in Spanish (Peru) and lives in `src/lib/copy.ts`. Raffle details (prizes, price, draw date, contact) live in `src/lib/raffle-config.ts`. The number of tickets lives in the database (`app_settings`, key `total_numbers`).

## Features

- **Login**: one shared account (`APP_USERNAME` + 4-digit PIN, bcrypt hash in `APP_PIN_HASH`). Signed httpOnly session cookie, valid for 30 days. Failed attempts are rate limited per IP (10 per 15 minutes). The account itself is never locked.
- **Board**: 1 to `total_numbers` (read from the server), live updates through Supabase Realtime, plus a re-sync 2 s after connecting, every 30 s while the tab is visible, and on focus. A Realtime INSERT on `raffle_numbers` (numbers were added) triggers a re-sync that also re-reads the total, so other devices see new numbers without reloading. Filters (Todos, Libres, Vendidos) and jump-to-number search.
- **Sale**: seller name (combobox that reuses existing spellings), buyer name and phone (country picker, auto-detects `+` prefixes, validated with `libphonenumber-js` on client and server, stored as E.164). Sales are atomic in the database.
- **Sold number**: "1. Abrir chat" (wa.me link with the message), "2. Compartir ticket" (PNG from `/api/ticket/[number]`, shared with `navigator.share` or downloaded), "Editar datos", "Liberar número" (with a confirmation dialog).
- **Resumen**: sales per seller, sortable list of all sales, "Exportar CSV" (one row per number up to the total, Spanish headers, UTF-8 with BOM, formula injection neutralized).
- **Agregar números** (discreet link on Resumen): adds 50 numbers at a time, up to 500. Needs the admin PIN (`ADMIN_PIN_HASH`, separate from the login PIN). Wrong admin PINs are rate limited per IP (5 per 15 minutes); the shared account is never locked.
- **Historial**: read-only activity log of every sale, edit, release, draw-link change and number expansion.
- **Avisar sorteo**: shared live-stream link stored in the database, buyers grouped by phone and filterable by seller, "Enviar aviso" WhatsApp buttons with per-device "Enviado ✓" marks.

## Project layout

```
supabase/migrations/        SQL migrations (apply in filename order)
scripts/hash-pin.mjs        Generates APP_PIN_HASH and ADMIN_PIN_HASH
src/proxy.ts                Redirects to /login when there is no valid session
src/app/login/              Login screen
src/app/(app)/              Authenticated screens: board, resumen, historial, aviso
src/app/api/                Route handlers (login, numbers, ticket, export, draw-link, ...)
src/components/             UI components
src/lib/                    copy.ts, raffle-config.ts, phone, session, validation, helpers
src/lib/server/             Server-only code (service-role Supabase client, data access)
src/assets/fonts/           Fonts bundled for the ticket image (Lobster, Nunito)
```

## Security model

- The browser uses the **anon key** only to read `raffle_numbers` (number, seller name, sold date) and to subscribe to Realtime. Buyer names and phones are in a separate `buyers` table that anon cannot read, so they never travel over Realtime.
- All writes go through the RPC functions `sell_number`, `update_sale`, `release_number`, `set_draw_link` and `expand_numbers`. Each runs in one transaction and writes to `activity_log`. Only `service_role` may execute them. The Next.js server calls them with `SUPABASE_SERVICE_ROLE_KEY` after checking the session cookie.
- `sell_number` uses a conditional `UPDATE ... WHERE sold_at IS NULL`. If two people sell the same number at the same time, the second one gets `already_sold` and the name of the seller who won.
- Seller names are normalized (trimmed, internal spaces collapsed) and matched case-insensitively against existing names, both in the UI and in the database (`canonical_seller_name`), so "ana " becomes "Ana".
- `expand_numbers(p_expected_total, p_amount)` only accepts `p_amount = 50`, locks the `total_numbers` row (`SELECT ... FOR UPDATE`) and adds nothing if the total is no longer the one the person saw (`stale_total`), so a double tap or two people adding at once adds 50 only once. It never goes past 500 (`max_reached`; the table check constraint is also 1 to 500). Rows, the new total and the `activity_log` entry are written in one transaction. `/api/admin/expand` calls it only after checking the session and the admin PIN.
- `release_number` accepts the `sold_at` the user saw, so a number that was released and sold again by someone else while the dialog was open is not released by mistake.

## Supabase setup

1. Create a **new** Supabase project.
2. Apply the migrations **in this order** (SQL Editor, or `supabase db push` with the Supabase CLI):
   1. `supabase/migrations/20261125000001_tables.sql`: tables (`raffle_numbers`, `buyers`, `activity_log`, `app_settings`, `login_failures`).
   2. `supabase/migrations/20261125000002_seed.sql`: seeds numbers 1 to 250 (the original size; migration 5 reduces them).
   3. `supabase/migrations/20261125000003_rpc_functions.sql`: RPC functions and their permissions.
   4. `supabase/migrations/20261125000004_rls_realtime.sql`: RLS, grants and the `supabase_realtime` publication.
   5. `supabase/migrations/20261126000005_reduce_to_100_numbers.sql`: reduces the raffle to 1 to 100 (deletes rows 101 to 250, replaces the range check, updates the RPC range checks). It aborts without changing anything if any number above 100 is sold. `activity_log` is not touched.
   6. `supabase/migrations/20261202000006_expand_to_200_numbers.sql`: moves the total to `app_settings` (`total_numbers` = 200), adds numbers 101 to 200 as free, changes the range check to 1 to 500, allows the `expand` action in `activity_log`, makes the RPC range checks use the stored total and adds `expand_numbers`. Backward compatible with the code from migration 5 (it keeps showing 100 until the new code is deployed).
   The migrations can be re-run safely.
3. In **Project Settings > API**, copy the project URL, the `anon` key and the `service_role` key.
4. Check that **Database > Publications > supabase_realtime** includes `raffle_numbers` (migration 4 adds it).

Differences from the suggested data model in the spec:
- `activity_log.number` is nullable and `action` also allows `draw_link`, because `set_draw_link` writes to the log as well.
- `login_failures` stores failed logins per hashed IP for rate limiting (the raw IP is never stored).
- `raffle_numbers` has a check that `seller_name` and `sold_at` are both set or both empty.

## Local development

```bash
npm install
cp .env.example .env.local
npm run hash-pin -- 1111      # copy the escaped line into .env.local
openssl rand -base64 48       # use as SESSION_SECRET
npm run dev
```

Open http://localhost:3000 and log in with `Usuario` / `1111`.

Other scripts: `npm run build`, `npm run lint`, `npm run typecheck`.

### Environment variables

| Name | Where | Notes |
| --- | --- | --- |
| `NEXT_PUBLIC_SUPABASE_URL` | browser + server | Supabase project URL |
| `NEXT_PUBLIC_SUPABASE_ANON_KEY` | browser + server | Read-only access to `raffle_numbers` and Realtime |
| `SUPABASE_SERVICE_ROLE_KEY` | server only | Calls the RPC functions. Never expose it. |
| `SESSION_SECRET` | server only | At least 32 random characters. Changing it logs everyone out. |
| `APP_USERNAME` | server only | `Usuario` (compared case-insensitively) |
| `APP_PIN_HASH` | server only | bcrypt hash from `npm run hash-pin -- <PIN>` |
| `ADMIN_PIN_HASH` | server only | bcrypt hash from `npm run hash-pin -- <admin PIN> --admin` (4 to 8 digits, different from the login PIN). Needed only to add numbers. |

**About `$` in `APP_PIN_HASH` and `ADMIN_PIN_HASH`:** bcrypt hashes contain `$`, which Next.js expands in `.env*` files. In `.env.local`, use the escaped line printed by the script (`\$2b\$12\$...`). In the Vercel dashboard, paste the raw hash without backslashes.

To change the PIN later: run `npm run hash-pin -- <new PIN>`, update `APP_PIN_HASH` in Vercel and redeploy. Existing sessions stay valid until they expire; rotate `SESSION_SECRET` too if you want to log everyone out.

## Deploying to Vercel

1. Push the project to a **new** GitHub repository.
2. In Vercel, **Add New > Project** and import the repository (framework preset: Next.js, default build settings).
3. Add the seven environment variables above for Production (and Preview if you use it).
4. Deploy. Log in with `Usuario` / `1111` and sell a test number, then release it.

## Changing the number of tickets

The current total is stored in the database (`app_settings`, key `total_numbers`) and read by the server for the grid, counters, search, API validation, CSV, ticket, summary and draw notice. The RPC functions validate against the same value. To add numbers, use **Resumen > Agregar números** with the admin PIN: it adds 50 at a time, up to the hard cap of 500 (`MAX_TOTAL_NUMBERS` in `src/lib/raffle-config.ts` and the check constraint on `raffle_numbers`). `FALLBACK_TOTAL_NUMBERS` (100) is used only if the setting is missing. Numbers are always shown with 3 digits (001 to 500).

Reducing the total is not supported from the app; it needs a migration like migration 5.

## Customizing

- **Raffle details** (prizes, price, draw date, contact): `src/lib/raffle-config.ts`.
- **Texts** (UI, WhatsApp messages, ticket, CSV headers): `src/lib/copy.ts`.
- **Logo**: add `public/logo-yoli.png` and redeploy. It is detected at build time and shown in the header; otherwise the text "Yoli Manualidades" is shown.
- **Colors and fonts**: `src/app/globals.css` (`@theme` tokens) and `src/app/layout.tsx`. The ticket image has its own palette in `src/app/api/ticket/[number]/route.tsx`.

## Notes

- The ticket route runs on the Node.js runtime and reads the TTF fonts from `src/assets/fonts` (included in the deployment through `outputFileTracingIncludes` in `next.config.ts`). Responses are `private, no-store`.
- "Enviado ✓" marks and the last seller name are stored in each phone's `localStorage`. They are per device by design.
- In the CSV, cells that start with `=`, `+`, `-` or `@` get a leading apostrophe to prevent formula injection. Phone numbers start with `+`, so they appear as `'+51 955 838 525` in Excel.
