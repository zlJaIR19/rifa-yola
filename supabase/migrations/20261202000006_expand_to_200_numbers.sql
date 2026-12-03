-- 0006: Move the number of tickets to the database, grow the raffle to 200 numbers and add
-- the expand_numbers RPC (adds 50 numbers at a time, up to a hard cap of 500).
--
-- Backward compatible: apply this BEFORE deploying the new app code. The code that is live
-- today keeps working and keeps showing 100 numbers, because it only reads and accepts
-- numbers 1 to 100 (its totalNumbers constant) and ignores rows above that, including the
-- Realtime INSERT events for 101 to 200. The RPCs below accept any number up to the total
-- stored in app_settings (200), so its sales, edits and releases of 1 to 100 still work.
-- The only visible change for the old code: Historial shows the new 'expand' entry with the
-- raw label "expand" until the new code is deployed.
--
-- Run the whole file at once (Supabase SQL Editor or `supabase db push`). Both run it as a
-- single transaction, so it is all or nothing. It can be re-run safely: it never lowers
-- total_numbers and never deletes rows.

-- 1. Hard cap on the number range: 1 to 500 (3 digits). Drop every CHECK constraint on
--    raffle_numbers that references only "number" (today: raffle_numbers_number_check,
--    "number between 1 and 100", created by migration 0005), then add the new one.
do $$
declare
  v_con record;
begin
  for v_con in
    select c.conname
    from pg_constraint c
    join pg_attribute a
      on a.attrelid = c.conrelid and a.attname = 'number'
    where c.conrelid = 'public.raffle_numbers'::regclass
      and c.contype = 'c'
      and c.conkey = array[a.attnum]
  loop
    execute format('alter table public.raffle_numbers drop constraint %I', v_con.conname);
    raise notice 'Dropped constraint %', v_con.conname;
  end loop;
end;
$$;

alter table public.raffle_numbers
  add constraint raffle_numbers_number_check check (number between 1 and 500);

-- 2. activity_log: allow the 'expand' action, which, like 'draw_link', has no number.
--    The action check was created inline by migration 0001, so Postgres named it
--    activity_log_action_check; find it by catalog anyway (only "action" referenced).
do $$
declare
  v_con record;
begin
  for v_con in
    select c.conname
    from pg_constraint c
    join pg_attribute a
      on a.attrelid = c.conrelid and a.attname = 'action'
    where c.conrelid = 'public.activity_log'::regclass
      and c.contype = 'c'
      and c.conkey = array[a.attnum]
  loop
    execute format('alter table public.activity_log drop constraint %I', v_con.conname);
    raise notice 'Dropped constraint %', v_con.conname;
  end loop;
end;
$$;

alter table public.activity_log
  add constraint activity_log_action_check
  check (action in ('sell', 'edit', 'release', 'draw_link', 'expand'));

alter table public.activity_log drop constraint if exists activity_log_number_required;
alter table public.activity_log
  add constraint activity_log_number_required
  check (action in ('draw_link', 'expand') or number is not null);

-- 3. Current number of tickets: app_settings 'total_numbers'. If the setting is missing or
--    not a number, fall back to the highest existing row.
create or replace function public.current_total_numbers()
returns int
language sql
stable
set search_path = public
as $$
  select coalesce(
    (select case when s.value ~ '^[0-9]{1,3}$' then s.value::int end
     from public.app_settings s
     where s.key = 'total_numbers'),
    (select max(r.number) from public.raffle_numbers r),
    0
  );
$$;

-- 4. Grow to 200: numbers 101 to 200 as free, total_numbers = 200 (never lowered), and an
--    'expand' entry in activity_log when the total actually changes.
do $$
declare
  v_target constant int := 200;
  v_old_text text;
  v_old int;
  v_rows int;
begin
  insert into public.raffle_numbers (number)
  select n from generate_series(101, v_target) as n
  on conflict (number) do nothing;

  select value into v_old_text
  from public.app_settings
  where key = 'total_numbers'
  for update;

  -- Before this migration there is no setting: the app used 100 (its totalNumbers constant).
  v_old := case when v_old_text ~ '^[0-9]{1,3}$' then v_old_text::int else 100 end;

  if v_old_text is null or v_old < v_target then
    insert into public.app_settings (key, value, updated_at)
    values ('total_numbers', v_target::text, now())
    on conflict (key) do update
      set value = excluded.value,
          updated_at = excluded.updated_at;

    if v_old < v_target then
      insert into public.activity_log (number, action, seller_name, old_values, new_values)
      values (
        null,
        'expand',
        null,
        jsonb_build_object('total_numbers', v_old),
        jsonb_build_object('total_numbers', v_target)
      );
    end if;
  else
    raise notice 'total_numbers is already %, left unchanged', v_old;
  end if;

  -- Sanity check: every number from 1 to the total must exist.
  select count(*) into v_rows
  from public.raffle_numbers
  where number between 1 and public.current_total_numbers();
  if v_rows <> public.current_total_numbers() then
    raise exception 'raffle_numbers has % rows between 1 and %, expected all of them',
      v_rows, public.current_total_numbers();
  end if;
end;
$$;

-- 5. Add numbers. Only the Next.js server calls this (service role), after checking the
--    session and the admin PIN. p_expected_total is the total the person saw: if it no longer
--    matches (double tap, or two people adding at once), nothing is added.
--    Like the other RPCs, expected failures return {"ok": false, "error": "<code>"} without
--    writing anything: invalid_amount, not_configured, stale_total, max_reached.
create or replace function public.expand_numbers(p_expected_total int, p_amount int)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_max constant int := 500;
  v_value text;
  v_current int;
  v_new int;
begin
  if p_amount is distinct from 50 then
    return jsonb_build_object('ok', false, 'error', 'invalid_amount');
  end if;

  -- Serializes concurrent calls: the second one waits here, then sees the new total.
  select value into v_value
  from public.app_settings
  where key = 'total_numbers'
  for update;

  if v_value is null or v_value !~ '^[0-9]{1,3}$' then
    return jsonb_build_object('ok', false, 'error', 'not_configured');
  end if;
  v_current := v_value::int;

  if p_expected_total is null or v_current <> p_expected_total then
    return jsonb_build_object('ok', false, 'error', 'stale_total', 'total', v_current);
  end if;

  v_new := v_current + p_amount;
  if v_new > v_max then
    return jsonb_build_object('ok', false, 'error', 'max_reached', 'total', v_current);
  end if;

  insert into public.raffle_numbers (number)
  select n from generate_series(v_current + 1, v_new) as n
  on conflict (number) do nothing;

  update public.app_settings
  set value = v_new::text,
      updated_at = now()
  where key = 'total_numbers';

  insert into public.activity_log (number, action, seller_name, old_values, new_values)
  values (
    null,
    'expand',
    null,
    jsonb_build_object('total_numbers', v_current),
    jsonb_build_object('total_numbers', v_new)
  );

  return jsonb_build_object('ok', true, 'old_total', v_current, 'new_total', v_new);
end;
$$;

-- 6. RPC functions that validate the number range: same bodies as migration 0005, only the
--    upper bound changes from the constant 100 to the current total. CREATE OR REPLACE keeps
--    their existing grants (service_role only).

create or replace function public.sell_number(
  p_number int,
  p_seller_name text,
  p_buyer_name text,
  p_phone text
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_seller text;
  v_buyer text := public.normalize_spaces(p_buyer_name);
  v_phone text := btrim(coalesce(p_phone, ''));
  v_sold_at timestamptz;
  v_existing_seller text;
begin
  if p_number is null or p_number < 1 or p_number > public.current_total_numbers() then
    return jsonb_build_object('ok', false, 'error', 'invalid_number');
  end if;

  v_seller := public.canonical_seller_name(p_seller_name);
  if v_seller is null or char_length(v_seller) not between 2 and 40 then
    return jsonb_build_object('ok', false, 'error', 'invalid_seller');
  end if;
  if v_buyer is null or char_length(v_buyer) not between 2 and 80 then
    return jsonb_build_object('ok', false, 'error', 'invalid_buyer');
  end if;
  if v_phone !~ '^\+[1-9][0-9]{6,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_phone');
  end if;

  update public.raffle_numbers
  set seller_name = v_seller,
      sold_at = now()
  where number = p_number
    and sold_at is null
  returning sold_at into v_sold_at;

  if not found then
    select seller_name into v_existing_seller
    from public.raffle_numbers
    where number = p_number;
    return jsonb_build_object('ok', false, 'error', 'already_sold', 'seller_name', v_existing_seller);
  end if;

  insert into public.buyers (number, name, phone, updated_at)
  values (p_number, v_buyer, v_phone, now())
  on conflict (number) do update
    set name = excluded.name,
        phone = excluded.phone,
        updated_at = excluded.updated_at;

  insert into public.activity_log (number, action, seller_name, old_values, new_values)
  values (
    p_number,
    'sell',
    v_seller,
    null,
    jsonb_build_object('seller_name', v_seller, 'buyer_name', v_buyer, 'phone', v_phone)
  );

  return jsonb_build_object(
    'ok', true,
    'number', p_number,
    'seller_name', v_seller,
    'buyer_name', v_buyer,
    'phone', v_phone,
    'sold_at', v_sold_at
  );
end;
$$;

create or replace function public.update_sale(
  p_number int,
  p_seller_name text,
  p_buyer_name text,
  p_phone text
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_seller text;
  v_buyer text := public.normalize_spaces(p_buyer_name);
  v_phone text := btrim(coalesce(p_phone, ''));
  v_old_seller text;
  v_sold_at timestamptz;
  v_old_buyer text;
  v_old_phone text;
  v_old jsonb := '{}'::jsonb;
  v_new jsonb := '{}'::jsonb;
begin
  if p_number is null or p_number < 1 or p_number > public.current_total_numbers() then
    return jsonb_build_object('ok', false, 'error', 'invalid_number');
  end if;

  v_seller := public.canonical_seller_name(p_seller_name);
  if v_seller is null or char_length(v_seller) not between 2 and 40 then
    return jsonb_build_object('ok', false, 'error', 'invalid_seller');
  end if;
  if v_buyer is null or char_length(v_buyer) not between 2 and 80 then
    return jsonb_build_object('ok', false, 'error', 'invalid_buyer');
  end if;
  if v_phone !~ '^\+[1-9][0-9]{6,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_phone');
  end if;

  select seller_name, sold_at into v_old_seller, v_sold_at
  from public.raffle_numbers
  where number = p_number
  for update;

  if v_sold_at is null then
    return jsonb_build_object('ok', false, 'error', 'not_sold');
  end if;

  select name, phone into v_old_buyer, v_old_phone
  from public.buyers
  where number = p_number
  for update;

  if v_old_seller is distinct from v_seller then
    v_old := v_old || jsonb_build_object('seller_name', v_old_seller);
    v_new := v_new || jsonb_build_object('seller_name', v_seller);
  end if;
  if v_old_buyer is distinct from v_buyer then
    v_old := v_old || jsonb_build_object('buyer_name', v_old_buyer);
    v_new := v_new || jsonb_build_object('buyer_name', v_buyer);
  end if;
  if v_old_phone is distinct from v_phone then
    v_old := v_old || jsonb_build_object('phone', v_old_phone);
    v_new := v_new || jsonb_build_object('phone', v_phone);
  end if;

  if v_new <> '{}'::jsonb then
    update public.raffle_numbers
    set seller_name = v_seller
    where number = p_number;

    insert into public.buyers (number, name, phone, updated_at)
    values (p_number, v_buyer, v_phone, now())
    on conflict (number) do update
      set name = excluded.name,
          phone = excluded.phone,
          updated_at = excluded.updated_at;

    insert into public.activity_log (number, action, seller_name, old_values, new_values)
    values (p_number, 'edit', v_seller, v_old, v_new);
  end if;

  return jsonb_build_object(
    'ok', true,
    'changed', v_new <> '{}'::jsonb,
    'number', p_number,
    'seller_name', v_seller,
    'buyer_name', v_buyer,
    'phone', v_phone,
    'sold_at', v_sold_at
  );
end;
$$;

create or replace function public.release_number(
  p_number int,
  p_expected_sold_at timestamptz default null
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v_old_seller text;
  v_sold_at timestamptz;
  v_old_buyer text;
  v_old_phone text;
begin
  if p_number is null or p_number < 1 or p_number > public.current_total_numbers() then
    return jsonb_build_object('ok', false, 'error', 'invalid_number');
  end if;

  select seller_name, sold_at into v_old_seller, v_sold_at
  from public.raffle_numbers
  where number = p_number
  for update;

  if v_sold_at is null then
    return jsonb_build_object('ok', false, 'error', 'not_sold');
  end if;

  if p_expected_sold_at is not null and v_sold_at <> p_expected_sold_at then
    return jsonb_build_object('ok', false, 'error', 'changed');
  end if;

  select name, phone into v_old_buyer, v_old_phone
  from public.buyers
  where number = p_number;

  delete from public.buyers where number = p_number;

  update public.raffle_numbers
  set seller_name = null,
      sold_at = null
  where number = p_number;

  insert into public.activity_log (number, action, seller_name, old_values, new_values)
  values (
    p_number,
    'release',
    v_old_seller,
    jsonb_build_object(
      'seller_name', v_old_seller,
      'buyer_name', v_old_buyer,
      'phone', v_old_phone,
      'sold_at', v_sold_at
    ),
    null
  );

  return jsonb_build_object('ok', true, 'number', p_number);
end;
$$;

-- 7. Only the service role may call the new functions. Supabase grants EXECUTE on new
--    functions to anon and authenticated by default, so revoke explicitly.
do $$
declare
  fn text;
begin
  foreach fn in array array[
    'public.current_total_numbers()',
    'public.expand_numbers(int, int)'
  ]
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn);
    execute format('grant execute on function %s to service_role', fn);
  end loop;
end;
$$;
