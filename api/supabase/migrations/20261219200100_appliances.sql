-- Appliances: a trade for home appliances, repaired by experts who have a shop (their own or a partner's).
--
--   * appliance_types: grinder, mixer, washing machine, fridge, AC, microwave, geyser, TV, RO.
--   * An appliance booking (book_appliances) holds one to five appliances, each with brand, age and the problem.
--     It is booked as an inspection visit (the existing diagnose-and-fix flow), so quotes, advice, cash,
--     ratings and claims all work as they do today.
--   * pro_appliances: the appliances an expert says he repairs. shops.appliances: what a shop repairs.
--     shop_links: an expert asks a shop to work with him on chosen appliances; staff approve.
--   * The rule: an appliance order is offered only to an expert who repairs EVERY appliance on it and has an
--     approved link to an active workshop shop that handles each of them (private.pro_can_do_appliance).
--   * Shops now carry address proof; going active needs it, and at least one appliance for a workshop.

do $$
declare v text;
begin
  select conname into v from pg_constraint
   where conrelid = 'public.pros'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%cardinality(trades)%';
  if v is not null then
    execute format('alter table public.pros drop constraint %I', v);
  end if;
end $$;
alter table public.pros add constraint pros_trades_check check (cardinality(trades) between 1 and 6);

-- ---------------------------------------------------------------------------
-- Appliance types and the catalogue
-- ---------------------------------------------------------------------------
create table public.appliance_types (
  code text primary key check (code ~ '^[a-z_]{2,30}$'),
  name_en text not null,
  name_hi text not null,
  sort_order integer not null default 0,
  is_active boolean not null default true
);
revoke all on public.appliance_types from anon, authenticated;
grant select on public.appliance_types to anon, authenticated;
alter table public.appliance_types enable row level security;
create policy "Everyone reads active appliance types" on public.appliance_types
  for select to anon, authenticated using (is_active or (select private.is_staff()));

insert into public.appliance_types (code, name_en, name_hi, sort_order) values
  ('grinder', 'Grinder', 'ग्राइंडर', 10),
  ('mixer', 'Mixer', 'मिक्सर', 20),
  ('washing_machine', 'Washing machine', 'वॉशिंग मशीन', 30),
  ('fridge', 'Fridge', 'फ़्रिज', 40),
  ('ac', 'AC', 'एसी', 50),
  ('microwave', 'Microwave', 'माइक्रोवेव', 60),
  ('geyser', 'Geyser', 'गीज़र', 70),
  ('tv', 'TV', 'टीवी', 80),
  ('ro', 'RO water purifier', 'आरओ वॉटर प्यूरीफ़ायर', 90);

create function private.appliance_types_valid(p text[]) returns boolean
language sql stable set search_path = ''
as $$
  select p is not null
     and cardinality(p) = (select count(distinct x) from unnest(p) x)
     and not exists (select 1 from unnest(p) x where not exists (select 1 from public.appliance_types t where t.code = x and t.is_active))
$$;
revoke all on function private.appliance_types_valid(text[]) from public, anon, authenticated;

insert into public.service_categories (code, trade, name_en, name_hi, sort_order) values
  ('ap_visit', 'appliances', 'Appliance visit', 'उपकरण विज़िट', 10),
  ('ap_repair', 'appliances', 'After inspection', 'जांच के बाद', 90)
on conflict (code) do nothing;

with s (code, category, job_type, name_en, name_hi, description_en, description_hi, sort_order, t1, t2, t3) as (
  values
    ('ap_inspection_visit', 'ap_visit', 'diagnose_and_fix', 'Appliance inspection visit', 'उपकरण जांच विज़िट',
      'An expert visits, finds the problem and gives a quote. The visit fee is waived if you book the repair.',
      'एक्सपर्ट आकर समस्या ढूँढता है और कोटेशन देता है। मरम्मत बुक करने पर विज़िट शुल्क माफ़।', 9000, 99, 99, 99),
    ('ap_grinder_repair', 'ap_repair', 'after_inspection', 'Grinder repair', 'ग्राइंडर रिपेयर', null, null, 9010, 449, 349, 249),
    ('ap_mixer_repair', 'ap_repair', 'after_inspection', 'Mixer repair', 'मिक्सर रिपेयर', null, null, 9020, 399, 299, 229),
    ('ap_washing_machine_repair', 'ap_repair', 'after_inspection', 'Washing machine repair', 'वॉशिंग मशीन रिपेयर', null, null, 9030, 699, 549, 399),
    ('ap_fridge_repair', 'ap_repair', 'after_inspection', 'Fridge repair', 'फ़्रिज रिपेयर', null, null, 9040, 799, 649, 449),
    ('ap_ac_repair', 'ap_repair', 'after_inspection', 'AC repair', 'एसी रिपेयर', null, null, 9050, 899, 749, 549),
    ('ap_microwave_repair', 'ap_repair', 'after_inspection', 'Microwave repair', 'माइक्रोवेव रिपेयर', null, null, 9060, 549, 449, 329),
    ('ap_geyser_repair', 'ap_repair', 'after_inspection', 'Geyser repair', 'गीज़र रिपेयर', null, null, 9070, 499, 399, 299),
    ('ap_tv_repair', 'ap_repair', 'after_inspection', 'TV repair', 'टीवी रिपेयर', null, null, 9080, 999, 799, 599),
    ('ap_ro_repair', 'ap_repair', 'after_inspection', 'RO water purifier repair', 'आरओ प्यूरीफ़ायर रिपेयर', null, null, 9090, 449, 349, 249)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, description_en, description_hi, sort_order)
  select s.code, c.trade, s.job_type::public.job_type, c.id, s.name_en, s.name_hi, s.description_en, s.description_hi, s.sort_order
    from s join public.service_categories c on c.code = s.category
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------------------
-- The appliances on a booking
-- ---------------------------------------------------------------------------
create table public.case_appliances (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete cascade,
  appliance_type text not null references public.appliance_types (code),
  brand text check (char_length(brand) <= 40),
  age_years smallint check (age_years between 0 and 40),
  problem text not null check (char_length(problem) between 3 and 300),
  created_at timestamptz not null default now(),
  unique (case_id, appliance_type)
);
create index case_appliances_case_idx on public.case_appliances (case_id);
revoke all on public.case_appliances from anon, authenticated;
grant select on public.case_appliances to authenticated;
alter table public.case_appliances enable row level security;
create policy "Customer, expert on the job and staff read the appliances" on public.case_appliances
  for select to authenticated
  using (
    (select private.is_staff())
    or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
    or (select private.is_on_case(case_id))
  );

-- ---------------------------------------------------------------------------
-- Experts, shops and links
-- ---------------------------------------------------------------------------
alter table public.shops
  add column appliances text[] not null default '{}',
  add column address_proof_kind text check (address_proof_kind in ('licence', 'rent_agreement', 'electricity_bill', 'other'));

create table public.pro_appliances (
  pro_id uuid not null references public.pros (id) on delete cascade,
  appliance_type text not null references public.appliance_types (code),
  primary key (pro_id, appliance_type)
);
revoke all on public.pro_appliances from anon, authenticated;
alter table public.pro_appliances enable row level security;

create table public.shop_links (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops (id) on delete cascade,
  pro_id uuid not null references public.pros (id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'approved', 'paused', 'removed')),
  appliances text[] not null check (cardinality(appliances) >= 1),
  note text check (char_length(note) <= 500),
  requested_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles (id),
  unique (shop_id, pro_id)
);
create index shop_links_pro_idx on public.shop_links (pro_id);
revoke all on public.shop_links from anon, authenticated;
alter table public.shop_links enable row level security;

-- Can this expert repair this appliance? He says he does, and an approved link to an active workshop shop
-- covers it (the shop and the link must both list it).
create function private.pro_can_do_appliance(p_pro uuid, p_type text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.pro_appliances pa where pa.pro_id = p_pro and pa.appliance_type = p_type)
     and exists (
       select 1 from public.shop_links l join public.shops s on s.id = l.shop_id
        where l.pro_id = p_pro and l.status = 'approved' and s.status = 'active'
          and 'workshop' = any (s.abilities) and p_type = any (l.appliances) and p_type = any (s.appliances))
$$;
create function private.pro_can_do_case_appliances(p_pro uuid, p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.case_appliances where case_id = p_case)
     and not exists (select 1 from public.case_appliances ca
                      where ca.case_id = p_case and not private.pro_can_do_appliance(p_pro, ca.appliance_type))
$$;
revoke all on function private.pro_can_do_appliance(uuid, text), private.pro_can_do_case_appliances(uuid, uuid) from public, anon, authenticated;

-- Which appliance types have at least one active expert who can repair them (so the app can say "not yet").
create function public.appliance_coverage() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select coalesce(jsonb_agg(t.code order by t.sort_order), '[]'::jsonb)
    from public.appliance_types t
   where t.is_active and exists (
     select 1 from public.pros p
      where p.status = 'active' and 'appliances' = any (p.trades) and private.pro_can_do_appliance(p.id, t.code))
$$;

-- Customer: book one to five appliances for a visit at a chosen slot.
-- p_appliances: [{"type": "grinder", "brand": "Preethi", "age_years": 3, "problem": "Not spinning"}]
-- Errors: invalid_appliances, plus everything book_case can say (home_not_found, invalid_slot, too_many_open, ...).
create function public.book_appliances(p_case_id uuid, p_home_id uuid, p_appliances jsonb, p_slot_start timestamptz)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_service uuid;
  v_desc text;
  v_types text[];
begin
  if v_user is null then
    raise exception using errcode = '42501', message = 'not_signed_in';
  end if;
  if exists (select 1 from public.cases where id = p_case_id and customer_id = v_user) then
    return p_case_id;
  end if;
  if p_slot_start is null then
    raise exception using errcode = 'P0001', message = 'now_unavailable';
  end if;
  if p_appliances is null or jsonb_typeof(p_appliances) <> 'array' or jsonb_array_length(p_appliances) not between 1 and 5
     or exists (
       select 1 from jsonb_array_elements(p_appliances) e
        where jsonb_typeof(e) <> 'object'
           or coalesce(e ->> 'type', '') = ''
           or char_length(coalesce(btrim(e ->> 'problem'), '')) not between 3 and 300
           or char_length(coalesce(e ->> 'brand', '')) > 40
           or (coalesce(e ->> 'age_years', '') <> '' and (e ->> 'age_years') !~ '^[0-9]{1,2}$')
     ) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  select array_agg(e ->> 'type') into v_types from jsonb_array_elements(p_appliances) e;
  if not private.appliance_types_valid(v_types) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  select id into v_service from public.services where code = 'ap_inspection_visit' and is_active;
  if v_service is null then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  select string_agg(
           t.name_en
             || case when nullif(btrim(coalesce(e ->> 'brand', '')), '') is not null or nullif(e ->> 'age_years', '') is not null
                     then ' (' || concat_ws(', ', nullif(btrim(coalesce(e ->> 'brand', '')), ''),
                                            case when nullif(e ->> 'age_years', '') is not null then (e ->> 'age_years') || ' yrs' end) || ')'
                     else '' end
             || ': ' || btrim(e ->> 'problem'), E'\n' order by t.sort_order)
    into v_desc
    from jsonb_array_elements(p_appliances) e
    join public.appliance_types t on t.code = e ->> 'type';

  perform public.book_case(p_case_id, p_home_id, 'appliances',
    jsonb_build_array(jsonb_build_object('service_id', v_service, 'quantity', 1)), p_slot_start, v_desc);

  insert into public.case_appliances (case_id, appliance_type, brand, age_years, problem)
  select p_case_id, e ->> 'type', nullif(btrim(coalesce(e ->> 'brand', '')), ''), nullif(e ->> 'age_years', '')::smallint, btrim(e ->> 'problem')
    from jsonb_array_elements(p_appliances) e;
  return p_case_id;
end;
$$;

-- Expert: the appliances he repairs (replaces the list). Having any adds the appliances trade; none removes it.
-- Errors: not_a_pro, invalid_appliances.
create function public.pro_set_appliances(p_types text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_trades public.trade[];
begin
  select trades into v_trades from public.pros where id = auth.uid() and status not in ('suspended', 'rejected');
  if not found then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  if p_types is null or not private.appliance_types_valid(p_types) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  delete from public.pro_appliances where pro_id = auth.uid();
  insert into public.pro_appliances (pro_id, appliance_type) select auth.uid(), x from unnest(p_types) x;
  v_trades := array_remove(v_trades, 'appliances');
  if cardinality(p_types) > 0 then
    v_trades := v_trades || 'appliances'::public.trade;
  end if;
  if cardinality(v_trades) > 0 then
    update public.pros set trades = v_trades where id = auth.uid();
  end if;
end;
$$;

-- Expert: his appliances, his shop links, and the active workshop shops he can ask to link with.
create function public.pro_appliance_setup()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.pros where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  return jsonb_build_object(
    'types', (select coalesce(jsonb_agg(pa.appliance_type order by t.sort_order), '[]'::jsonb)
                from public.pro_appliances pa join public.appliance_types t on t.code = pa.appliance_type
               where pa.pro_id = auth.uid()),
    'links', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', l.id, 'shop_id', s.id, 'shop_name', s.name, 'shop_address', s.address, 'status', l.status,
                'appliances', l.appliances, 'note', l.note) order by l.requested_at desc), '[]'::jsonb)
                from public.shop_links l join public.shops s on s.id = l.shop_id
               where l.pro_id = auth.uid() and l.status <> 'removed'),
    'shops', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', s.id, 'name', s.name, 'address', s.address, 'hours', s.hours, 'phone', s.phone,
                'appliances', s.appliances) order by s.name), '[]'::jsonb)
                from public.shops s
               where s.status = 'active' and 'workshop' = any (s.abilities) and cardinality(s.appliances) > 0)
  );
end;
$$;

-- Expert: ask a shop to work with him on chosen appliances (staff approve it).
-- Errors: not_a_pro, not_found (no such active workshop), invalid_appliances (not ones the shop repairs and he repairs), link_exists.
create function public.pro_request_link(p_shop_id uuid, p_appliances text[])
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop public.shops;
  v_id uuid;
begin
  if not exists (select 1 from public.pros where id = auth.uid() and status not in ('suspended', 'rejected')) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  select * into v_shop from public.shops where id = p_shop_id and status = 'active' and 'workshop' = any (abilities);
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_appliances is null or cardinality(p_appliances) = 0 or not private.appliance_types_valid(p_appliances)
     or not (p_appliances <@ v_shop.appliances)
     or exists (select 1 from unnest(p_appliances) x
                 where not exists (select 1 from public.pro_appliances pa where pa.pro_id = auth.uid() and pa.appliance_type = x)) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  if exists (select 1 from public.shop_links where shop_id = p_shop_id and pro_id = auth.uid() and status in ('pending', 'approved', 'paused')) then
    raise exception using errcode = 'P0001', message = 'link_exists';
  end if;
  insert into public.shop_links (shop_id, pro_id, appliances) values (p_shop_id, auth.uid(), p_appliances)
  on conflict (shop_id, pro_id) do update
     set status = 'pending', appliances = excluded.appliances, requested_at = now(), decided_at = null, decided_by = null, note = null
  returning id into v_id;
  return v_id;
end;
$$;

-- Expert: end a link (or withdraw a request). Errors: not_found.
create function public.pro_cancel_link(p_link_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.shop_links set status = 'removed', decided_at = now() where id = p_link_id and pro_id = auth.uid() and status <> 'removed';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

-- Staff: links to review, newest first (optionally one status).
create function public.staff_shop_links(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', l.id, 'status', l.status, 'appliances', l.appliances, 'note', l.note,
             'requested_at', l.requested_at, 'decided_at', l.decided_at,
             'shop_id', s.id, 'shop_name', s.name, 'shop_address', s.address, 'shop_status', s.status, 'shop_appliances', s.appliances,
             'pro_id', p.id, 'pro_name', p.full_name, 'pro_phone', au.phone, 'pro_level', p.level,
             'pro_appliances', (select coalesce(jsonb_agg(pa.appliance_type), '[]'::jsonb) from public.pro_appliances pa where pa.pro_id = p.id)
           ) order by (l.status <> 'pending'), l.requested_at desc)
      from public.shop_links l
      join public.shops s on s.id = l.shop_id
      join public.pros p on p.id = l.pro_id
      join auth.users au on au.id = p.id
     where l.status <> 'removed' and (p_status is null or l.status = p_status)
  ), '[]'::jsonb);
end;
$$;

-- Staff: approve (for chosen appliances, default what he asked), pause or remove a link. Pause and remove need a note.
-- Errors: not_found, invalid_step (the shop is not an active workshop, or a missing note), invalid_appliances.
create function public.staff_decide_link(p_link_id uuid, p_status text, p_appliances text[] default null, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_link public.shop_links;
  v_shop public.shops;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_appl text[];
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_link from public.shop_links where id = p_link_id for update;
  if not found or v_link.status = 'removed' then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('approved', 'paused', 'removed') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_status in ('paused', 'removed') and (v_note is null or char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_appl := coalesce(p_appliances, v_link.appliances);
  if p_status = 'approved' then
    select * into v_shop from public.shops where id = v_link.shop_id;
    if v_shop.status <> 'active' or not ('workshop' = any (v_shop.abilities)) then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    if cardinality(v_appl) = 0 or not private.appliance_types_valid(v_appl) or not (v_appl <@ v_shop.appliances) then
      raise exception using errcode = 'P0001', message = 'invalid_appliances';
    end if;
  end if;
  update public.shop_links
     set status = p_status, appliances = v_appl, note = coalesce(v_note, note), decided_at = now(), decided_by = auth.uid()
   where id = p_link_id;
end;
$$;

revoke execute on function public.appliance_coverage(), public.book_appliances(uuid, uuid, jsonb, timestamptz),
  public.pro_set_appliances(text[]), public.pro_appliance_setup(), public.pro_request_link(uuid, text[]),
  public.pro_cancel_link(uuid), public.staff_shop_links(text), public.staff_decide_link(uuid, text, text[], text) from public, anon;
grant execute on function public.appliance_coverage(), public.book_appliances(uuid, uuid, jsonb, timestamptz),
  public.pro_set_appliances(text[]), public.pro_appliance_setup(), public.pro_request_link(uuid, text[]),
  public.pro_cancel_link(uuid), public.staff_shop_links(text), public.staff_decide_link(uuid, text, text[], text) to authenticated;

-- ---------------------------------------------------------------------------
-- Shops: appliances and address proof (going active needs both for a workshop)
-- ---------------------------------------------------------------------------
create or replace function public.staff_shops(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', s.id, 'name', s.name, 'address', s.address, 'pincode', s.pincode,
             'lat', extensions.st_y(s.location::extensions.geometry), 'lng', extensions.st_x(s.location::extensions.geometry),
             'phone', s.phone, 'hours', s.hours, 'abilities', s.abilities, 'appliances', s.appliances,
             'address_proof_kind', s.address_proof_kind, 'status', s.status,
             'owner_name', s.owner_name, 'licence_note', s.licence_note, 'owner_id_last4', s.owner_id_last4,
             'deposit_paise', s.deposit_paise, 'visited_at', s.visited_at, 'note', s.note, 'created_at', s.created_at
           ) order by (s.status in ('rejected', 'paused')), s.created_at desc)
      from public.shops s
     where p_status is null or s.status = p_status
  ), '[]'::jsonb);
end;
$$;

create or replace function public.staff_save_shop(p_id uuid, p_shop jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := p_id;
  v_lat double precision;
  v_lng double precision;
  v_abilities text[];
  v_appliances text[];
  v_loc extensions.geography;
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_shop is null or jsonb_typeof(p_shop) <> 'object' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  begin
    v_lat := (p_shop ->> 'lat')::double precision;
    v_lng := (p_shop ->> 'lng')::double precision;
    select array_agg(a) into v_abilities from jsonb_array_elements_text(coalesce(p_shop -> 'abilities', '[]'::jsonb)) a;
    select coalesce(array_agg(a), '{}') into v_appliances from jsonb_array_elements_text(coalesce(p_shop -> 'appliances', '[]'::jsonb)) a;
  exception when others then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  if v_lat is null or v_lng is null or v_lat not between -90 and 90 or v_lng not between -180 and 180 then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if not private.appliance_types_valid(v_appliances) then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  v_loc := extensions.st_setsrid(extensions.st_makepoint(v_lng, v_lat), 4326)::extensions.geography;

  begin
    if v_id is null then
      insert into public.shops (name, address, pincode, location, phone, hours, abilities, owner_name, licence_note,
                                owner_id_last4, deposit_paise, visited_at, appliances, address_proof_kind, created_by)
      values (btrim(p_shop ->> 'name'), btrim(p_shop ->> 'address'), btrim(p_shop ->> 'pincode'), v_loc,
              btrim(p_shop ->> 'phone'), nullif(btrim(coalesce(p_shop ->> 'hours', '')), ''), v_abilities,
              nullif(btrim(coalesce(p_shop ->> 'owner_name', '')), ''), nullif(btrim(coalesce(p_shop ->> 'licence_note', '')), ''),
              nullif(upper(btrim(coalesce(p_shop ->> 'owner_id_last4', ''))), ''),
              coalesce((p_shop ->> 'deposit_paise')::int, 0),
              case when (p_shop ->> 'visited') = 'true' then now() end, v_appliances,
              nullif(btrim(coalesce(p_shop ->> 'address_proof_kind', '')), ''), auth.uid())
      returning id into v_id;
    else
      update public.shops set
             name = btrim(p_shop ->> 'name'), address = btrim(p_shop ->> 'address'), pincode = btrim(p_shop ->> 'pincode'),
             location = v_loc, phone = btrim(p_shop ->> 'phone'),
             hours = nullif(btrim(coalesce(p_shop ->> 'hours', '')), ''), abilities = v_abilities,
             owner_name = nullif(btrim(coalesce(p_shop ->> 'owner_name', '')), ''),
             licence_note = nullif(btrim(coalesce(p_shop ->> 'licence_note', '')), ''),
             owner_id_last4 = nullif(upper(btrim(coalesce(p_shop ->> 'owner_id_last4', ''))), ''),
             deposit_paise = coalesce((p_shop ->> 'deposit_paise')::int, 0), appliances = v_appliances,
             address_proof_kind = nullif(btrim(coalesce(p_shop ->> 'address_proof_kind', '')), ''),
             visited_at = case when (p_shop ->> 'visited') = 'true' then coalesce(visited_at, now()) else visited_at end
       where id = v_id;
      if not found then
        raise exception using errcode = 'P0001', message = 'not_found';
      end if;
    end if;
  exception
    when check_violation or invalid_text_representation or not_null_violation or numeric_value_out_of_range then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  return v_id;
end;
$$;

create or replace function public.staff_set_shop_status(p_id uuid, p_status text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.shops;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v from public.shops where id = p_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('verifying', 'active', 'paused', 'rejected') or v.status = 'rejected' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_status in ('paused', 'rejected') and (v_note is null or char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if p_status = 'active' and (v.visited_at is null or v.licence_note is null or v.owner_id_last4 is null or v.deposit_paise <= 0
                          or v.address_proof_kind is null or ('workshop' = any (v.abilities) and cardinality(v.appliances) = 0)) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shops set status = p_status, note = coalesce(v_note, note) where id = p_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Matching: appliance orders go only to experts with an approved shop for every appliance.
-- ---------------------------------------------------------------------------
create or replace function private.match_job(p_job_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_trade public.trade;
  v_customer uuid;
  v_zone uuid;
  v_location extensions.geography;
  v_now boolean;
  v_slot timestamptz;
  v_radius_m integer;
  v_window interval;
begin
  select * into v_job from public.jobs where id = p_job_id for update;
  if not found then
    return;
  end if;

  update public.job_offers
     set status = 'expired', responded_at = now()
   where job_id = p_job_id and status = 'pending' and expires_at <= now();

  if v_job.status <> 'requested' then
    return;
  end if;
  if exists (select 1 from public.job_offers where job_id = p_job_id and status = 'pending') then
    return;
  end if;

  select c.trade, c.customer_id, c.requested_now and v_job.next_visit_start is null,
         coalesce(v_job.next_visit_start, c.slot_start),
         coalesce(h.zone_id, (select z.id from public.zones z where z.is_active order by z.created_at limit 1)),
         h.location
    into v_trade, v_customer, v_now, v_slot, v_zone, v_location
    from public.cases c
    join public.homes h on h.id = c.home_id
   where c.id = v_job.case_id;

  if v_now and now() - v_job.search_started_at
                > make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes')) then
    return;
  end if;

  v_radius_m := case when now() - v_job.search_started_at > interval '60 seconds' then 10000 else 5000 end;
  v_window := case when v_now then interval '45 seconds'
                   else make_interval(mins => (select value::int from private.settings where key = 'scheduled_offer_minutes'))
              end;

  insert into public.job_offers (job_id, pro_id, round, expires_at)
  select p_job_id, p.id, v_job.search_round + 1, now() + v_window
    from public.pros p
   where p.status = 'active'
     and p.is_online
     and v_trade = any (p.trades)
     -- Appliances: only an expert who repairs every appliance on the booking and has an approved shop for each.
     and (v_trade <> 'appliances' or private.pro_can_do_case_appliances(p.id, v_job.case_id))
     and p.id <> v_customer
     and (p.home_zone_id is null or p.home_zone_id = v_zone)
     and not exists (select 1 from public.job_offers o where o.job_id = p_job_id and o.pro_id = p.id)
     -- "Now": only pros with the app open, not on a live visit or with a next visit within 3 hours
     -- (their own, or one they go along on).
     and (not v_now or (
       p.last_seen_at > now() - interval '2 minutes'
       and not exists (
         select 1 from public.jobs j
          where (j.pro_id = p.id
                 or exists (select 1 from public.job_partners jp
                             where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
            and (j.status in ('en_route', 'arrived', 'started')
                 or (j.status = 'accepted' and (j.next_visit_start is null or j.next_visit_start < now() + interval '3 hours')))
       )
     ))
     -- Scheduled: not if the pro already has a visit in that slot.
     and (v_now or v_slot is null or not exists (
       select 1 from public.jobs j join public.cases c2 on c2.id = j.case_id
        where (j.pro_id = p.id
               or exists (select 1 from public.job_partners jp
                           where jp.job_id = j.id and jp.pro_id = p.id and jp.status = 'active'))
          and j.status in ('accepted', 'en_route', 'arrived', 'started')
          and coalesce(j.next_visit_start, c2.slot_start) = v_slot
     ))
     and (v_location is null or p.last_location is null
          or extensions.st_dwithin(p.last_location, v_location, v_radius_m))
   order by case when v_location is not null and p.last_location is not null
                 then extensions.st_distance(p.last_location, v_location) end nulls last,
            p.level desc,
            random()
   limit 3;

  if found then
    update public.jobs set search_round = search_round + 1 where id = p_job_id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Expert offers and jobs show the appliances.
-- ---------------------------------------------------------------------------
create or replace function public.pro_offers()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pro uuid := auth.uid();
begin
  if not exists (select 1 from public.pros where id = v_pro and status = 'active') then
    return '[]'::jsonb;
  end if;
  update public.pros set last_seen_at = now()
   where id = v_pro and (last_seen_at is null or last_seen_at < now() - interval '20 seconds');
  perform private.match_open_jobs();

  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'job_id', j.id,
             'expires_at', o.expires_at,
             'trade', c.trade,
             'requested_now', c.requested_now and j.next_visit_start is null,
             'slot_start', coalesce(j.next_visit_start, c.slot_start),
             'estimate_paise', c.estimate_paise,
             'area', coalesce(h.landmark || ', ', '') || h.pincode,
             'items', (select coalesce(jsonb_agg(jsonb_build_object(
                         'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                         from public.case_items ci join public.services s on s.id = ci.service_id
                        where ci.case_id = c.id),
             'appliances', (select coalesce(jsonb_agg(jsonb_build_object('name_en', at.name_en, 'name_hi', at.name_hi) order by ca.created_at), '[]'::jsonb)
                              from public.case_appliances ca join public.appliance_types at on at.code = ca.appliance_type
                             where ca.case_id = c.id)
           ) order by o.expires_at)
      from public.job_offers o
      join public.jobs j on j.id = o.job_id
      join public.cases c on c.id = j.case_id
      join public.homes h on h.id = c.home_id
     where o.pro_id = v_pro and o.status = 'pending' and o.expires_at > now() and j.status = 'requested'
  ), '[]'::jsonb);
end;
$$;

create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'role', case when j.pro_id = auth.uid() then 'lead' else 'partner' end,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', case when j.pro_id = auth.uid() then c.estimate_paise end,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id),
           'quote_total_paise', case when j.pro_id = auth.uid() then c.quote_total_paise end,
           'quote_note', c.quote_note,
           'quote', (select coalesce(jsonb_agg(jsonb_build_object(
                       'service_id', qi.service_id, 'name_en', s.name_en, 'name_hi', s.name_hi,
                       'quantity', qi.quantity, 'unit_price_paise', qi.unit_price_paise) order by s.sort_order), '[]'::jsonb)
                       from public.quote_items qi join public.services s on s.id = qi.service_id
                      where qi.case_id = c.id and j.pro_id = auth.uid()),
           'quote_parts', (select coalesce(jsonb_agg(jsonb_build_object(
                       'part_id', qp.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                       'quantity', qp.quantity, 'unit_price_paise', qp.unit_price_paise) order by pt.sort_order), '[]'::jsonb)
                       from public.quote_parts qp join public.parts pt on pt.id = qp.part_id
                      where qp.case_id = c.id and j.pro_id = auth.uid()),
           'advice_only', c.advice_only,
           'appliances', (select coalesce(jsonb_agg(jsonb_build_object(
                          'type', ca.appliance_type, 'name_en', at.name_en, 'name_hi', at.name_hi,
                          'brand', ca.brand, 'age_years', ca.age_years, 'problem', ca.problem) order by ca.created_at), '[]'::jsonb)
                          from public.case_appliances ca join public.appliance_types at on at.code = ca.appliance_type
                         where ca.case_id = c.id),
           'photos', (select coalesce(jsonb_agg(jsonb_build_object('path', cp.path, 'kind', cp.kind) order by cp.created_at), '[]'::jsonb)
                        from public.case_photos cp where cp.case_id = c.id),
           'bringing', (select coalesce(jsonb_agg(jsonb_build_object(
                          'part_id', jb.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                          'quantity', jb.quantity, 'price_paise', pr.price_paise) order by pt.sort_order), '[]'::jsonb)
                        from public.job_bring jb
                        join public.parts pt on pt.id = jb.part_id
                        left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = c.city_tier
                       where jb.job_id = j.id),
           'visit_no', j.visit_no,
           'next_visit_end', j.next_visit_end,
           'extension', (select jsonb_build_object('id', e.id, 'status', e.status, 'slot_start', e.slot_start)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status in ('pending', 'declined')
                            and j.pro_id = auth.uid()
                          order by e.created_at desc limit 1),
           'handover', (select jsonb_build_object('done', e.done_note, 'left', e.left_note)
                          from public.job_extensions e
                         where e.case_id = c.id and e.status = 'approved'
                         order by e.created_at desc limit 1),
           'lead_name', lp.full_name,
           'can_ask', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null,
           'can_give', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null and j.given_by is null,
           'sent_by', (select jsonb_build_object('crew_name', cr.name, 'giver_name', gp.full_name)
                         from public.crews cr, public.pros gp
                        where cr.id = j.crew_id and gp.id = j.given_by and j.pro_id = auth.uid()),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'pro_id', pp.id, 'name', pp.full_name, 'photo_path', pp.photo_path) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
           'requests', (select coalesce(jsonb_agg(jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'status', r.status, 'pro_id', rp.id, 'name', rp.full_name)
                          order by r.created_at), '[]'::jsonb)
                          from public.crew_job_requests r join public.pros rp on rp.id = r.to_pro
                         where r.job_id = j.id and r.from_pro = auth.uid() and j.pro_id = auth.uid()
                           and (r.status = 'pending' or (r.status = 'declined' and r.decided_at > now() - interval '1 day')))
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    join public.pros lp on lp.id = j.pro_id
    left join public.profiles pr on pr.id = c.customer_id
   where (j.pro_id = auth.uid()
          or exists (select 1 from public.job_partners jp
                      where jp.job_id = j.id and jp.pro_id = auth.uid() and jp.status = 'active'))
     and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;
