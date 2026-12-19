-- Shop operating hours and availability (like restaurant availability on a delivery app).
--
-- Extends the existing shop_hours (one opening and closing time per weekday; a weekday with no row is a closed day):
--   * shops.timezone       the shop's own time zone (every hour below is read in it; India is one zone today)
--   * shops.manual_closed  the owner's Open/Closed switch (stays closed until switched back)
--   * shops.closed_until   temporary closure (holiday, personal reasons) that ends by itself; closed_reason is optional
--   * shop_special_hours   hours for one date: closed that day, or different opening and closing times
--   * private.shop_status  the single place that works out open / closed now, when it closes, and the next opening
--   * shop_availability / shop_set_availability   owner (any shop member) reads and edits all of it
-- Rules (see shops_for_materials and pro_choose_shop in the earlier migrations):
--   * a closed shop is never offered for a NEW procurement request, and cannot be chosen for one;
--   * orders already confirmed stay fully usable (confirm, ready, hand over, return) whether or not the shop is open;
--   * a shop with no hours configured at all (older records) is treated as available, reported as "hours not set".
-- Errors: not_found, invalid_shop (bad hours, dates or reason), invalid_step (a rejected shop).

alter table public.shops
  add column timezone text not null default 'Asia/Kolkata',
  add column manual_closed boolean not null default false,
  add column closed_until timestamptz,
  add column closed_reason text check (char_length(closed_reason) <= 120);

create table public.shop_special_hours (
  shop_id uuid not null references public.shops (id) on delete cascade,
  on_date date not null,
  closed boolean not null default false,
  opens time,
  closes time,
  note text check (char_length(note) <= 120),
  primary key (shop_id, on_date),
  check ((closed and opens is null and closes is null) or (not closed and opens is not null and closes is not null and closes > opens))
);
revoke all on public.shop_special_hours from anon, authenticated;
alter table public.shop_special_hours enable row level security;
grant select on public.shop_special_hours to authenticated;
create policy "Shop members and staff read special hours" on public.shop_special_hours for select to authenticated
  using ((select private.is_staff()) or (select private.is_shop_member(shop_id)));

-- Open or closed at a moment, in the shop's own time zone.
-- Returns {open (true/false), scheduled, reason, note, closes_at, next_open, timezone}.
--   reason (when closed): manual | temporary | holiday (special date marked closed) | schedule (outside hours or a closed day)
--   next_open: the next time the shop opens, looking 21 days ahead; null for a manual closure (it reopens when the
--   owner switches it back) or when nothing opens in that time.
create function private.shop_status(p_shop uuid, p_at timestamptz default now())
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.shops;
  v_local_day date;
  v_day date;
  v_off integer;
  v_has boolean;
  v_closed boolean;
  v_opens time;
  v_closes time;
  v_start timestamptz;
  v_end timestamptz;
  v_from timestamptz := p_at;
  v_temp boolean;
  v_next timestamptz;
  v_reason text;
begin
  select * into s from public.shops where id = p_shop;
  if not found then
    return null;
  end if;
  v_local_day := (p_at at time zone s.timezone)::date;

  if not (exists (select 1 from public.shop_hours where shop_id = p_shop)
          or exists (select 1 from public.shop_special_hours where shop_id = p_shop and on_date >= v_local_day)) then
    return jsonb_build_object('open', true, 'scheduled', false, 'reason', null, 'note', null, 'closes_at', null,
                              'next_open', null, 'timezone', s.timezone);
  end if;
  if s.manual_closed then
    return jsonb_build_object('open', false, 'scheduled', true, 'reason', 'manual', 'note', s.closed_reason, 'closes_at', null,
                              'next_open', null, 'timezone', s.timezone);
  end if;
  v_temp := s.closed_until is not null and s.closed_until > p_at;
  if v_temp then
    v_from := s.closed_until;
  end if;

  for v_off in 0..21 loop
    v_day := v_local_day + v_off;
    v_has := false;
    v_closed := false;
    select sp.closed, sp.opens, sp.closes, true into v_closed, v_opens, v_closes, v_has
      from public.shop_special_hours sp where sp.shop_id = p_shop and sp.on_date = v_day;
    if not found then
      v_closed := false;
      select h.opens, h.closes, true into v_opens, v_closes, v_has
        from public.shop_hours h where h.shop_id = p_shop and h.weekday = extract(dow from v_day)::smallint;
      if not found then
        v_has := false;
      end if;
    end if;
    if v_off = 0 and not v_has then
      v_reason := 'schedule';
    elsif v_off = 0 and v_closed then
      v_reason := 'holiday';
    end if;
    if not v_has or v_closed then
      continue;
    end if;
    v_start := (v_day + v_opens) at time zone s.timezone;
    v_end := (v_day + v_closes) at time zone s.timezone;
    if v_off = 0 and not v_temp and p_at >= v_start and p_at < v_end then
      return jsonb_build_object('open', true, 'scheduled', true, 'reason', null, 'note', null, 'closes_at', v_end,
                                'next_open', null, 'timezone', s.timezone);
    end if;
    if v_end > v_from and v_end > p_at then
      v_next := greatest(v_start, v_from, p_at);
      exit;
    end if;
  end loop;

  if v_temp then
    v_reason := 'temporary';
  elsif v_reason is null then
    v_reason := 'schedule';
  end if;
  return jsonb_build_object('open', false, 'scheduled', true, 'reason', v_reason,
                            'note', case when v_temp then s.closed_reason end, 'closes_at', null,
                            'next_open', v_next, 'timezone', s.timezone);
end;
$$;

-- Available for a new request: open now, or no hours configured at all.
create function private.shop_is_open(p_shop uuid, p_at timestamptz default now())
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((private.shop_status(p_shop, p_at) ->> 'open')::boolean, false)
$$;

revoke all on function private.shop_status(uuid, timestamptz), private.shop_is_open(uuid, timestamptz) from public, anon, authenticated;

-- Everything the owner can edit, and how the shop looks right now.
create function public.shop_availability(p_shop_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.shops;
begin
  if not (private.is_staff() or private.is_shop_member(p_shop_id)) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into s from public.shops where id = p_shop_id;
  return jsonb_build_object(
    'timezone', s.timezone,
    'manual_closed', s.manual_closed,
    'closed_until', case when s.closed_until > now() then s.closed_until end,
    'closed_reason', s.closed_reason,
    'schedule', (select coalesce(jsonb_agg(jsonb_build_object('weekday', h.weekday, 'opens', to_char(h.opens, 'HH24:MI'),
                   'closes', to_char(h.closes, 'HH24:MI')) order by h.weekday), '[]'::jsonb)
                   from public.shop_hours h where h.shop_id = p_shop_id),
    'special', (select coalesce(jsonb_agg(jsonb_build_object('date', sp.on_date, 'closed', sp.closed,
                   'opens', to_char(sp.opens, 'HH24:MI'), 'closes', to_char(sp.closes, 'HH24:MI'), 'note', sp.note)
                   order by sp.on_date), '[]'::jsonb)
                   from public.shop_special_hours sp
                  where sp.shop_id = p_shop_id and sp.on_date >= (now() at time zone s.timezone)::date),
    'status', private.shop_status(p_shop_id));
end;
$$;

-- Owner (or any member) edits availability. Only the keys sent change:
--   schedule        [{weekday 0-6 (0 = Sunday), opens 'HH:MM', closes 'HH:MM'}], a day left out is a closed day
--   manual_closed   true to close now until switched back
--   closed_until    ISO time of a temporary closure, or null to end it; closed_reason a short note (or null)
--   special         [{date, closed, opens, closes, note}]: replaces every upcoming special date
create function public.shop_set_availability(p_shop_id uuid, p_data jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.shops;
  v_today date;
  v_until timestamptz;
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if not private.is_shop_member(p_shop_id) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into s from public.shops where id = p_shop_id for update;
  if s.status = 'rejected' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_today := (now() at time zone s.timezone)::date;

  begin
    if p_data ? 'schedule' then
      if jsonb_typeof(p_data -> 'schedule') <> 'array' or jsonb_array_length(p_data -> 'schedule') > 7 then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      delete from public.shop_hours where shop_id = p_shop_id;
      insert into public.shop_hours (shop_id, weekday, opens, closes)
      select p_shop_id, (e ->> 'weekday')::smallint, (e ->> 'opens')::time, (e ->> 'closes')::time
        from jsonb_array_elements(p_data -> 'schedule') e;
    end if;

    if p_data ? 'special' then
      if jsonb_typeof(p_data -> 'special') <> 'array' or jsonb_array_length(p_data -> 'special') > 60 then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      if exists (select 1 from jsonb_array_elements(p_data -> 'special') e
                  where (e ->> 'date')::date < v_today or (e ->> 'date')::date > v_today + 365) then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      delete from public.shop_special_hours where shop_id = p_shop_id and on_date >= v_today;
      insert into public.shop_special_hours (shop_id, on_date, closed, opens, closes, note)
      select p_shop_id, (e ->> 'date')::date, coalesce((e ->> 'closed')::boolean, false),
             case when coalesce((e ->> 'closed')::boolean, false) then null else (e ->> 'opens')::time end,
             case when coalesce((e ->> 'closed')::boolean, false) then null else (e ->> 'closes')::time end,
             nullif(btrim(e ->> 'note'), '')
        from jsonb_array_elements(p_data -> 'special') e;
    end if;

    if p_data ? 'manual_closed' then
      update public.shops set manual_closed = (p_data ->> 'manual_closed')::boolean where id = p_shop_id;
    end if;
    if p_data ? 'closed_until' then
      v_until := nullif(p_data ->> 'closed_until', '')::timestamptz;
      if v_until is not null and (v_until <= now() or v_until > now() + interval '90 days') then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      update public.shops set closed_until = v_until where id = p_shop_id;
    end if;
    if p_data ? 'closed_reason' then
      update public.shops set closed_reason = nullif(btrim(p_data ->> 'closed_reason'), '') where id = p_shop_id;
    end if;
  exception
    when check_violation or invalid_text_representation or not_null_violation or datetime_field_overflow
         or invalid_datetime_format or unique_violation or null_value_not_allowed or invalid_parameter_value then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
end;
$$;

revoke all on function public.shop_availability(uuid), public.shop_set_availability(uuid, jsonb) from public, anon;
grant execute on function public.shop_availability(uuid), public.shop_set_availability(uuid, jsonb) to authenticated;
