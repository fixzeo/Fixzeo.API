-- Parts on quotes, advice-only visits and survey-first jobs.
--
--   * parts / part_rate_card: a price list of common parts per city tier. The server sets the price
--     of a part line from this list (a pro cannot change it), so a quote shows labour and parts apart.
--     The pro keeps the whole part price; the labour split (80/18/2) applies to labour only.
--   * quote_parts: the part lines of a quote. cases.quote_total_paise = labour + parts, and
--     cases.parts_total_paise says how much of it is parts.
--   * submit_advice: the pro found nothing to fix (or only advice to give). The visit ends, the
--     customer pays only the visit fee and keeps the pro's note.
--   * services.survey_first: long jobs (full house rewiring, modular kitchen, ...). The customer books a
--     survey visit and the price comes from the quote; the quote cap for these is higher
--     (private.settings quote_max_factor_survey), because 2x of a "starting price" is not a real price.

insert into private.settings (key, value) values ('quote_max_factor_survey', '5') on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Survey-first services
-- ---------------------------------------------------------------------------
alter table public.services add column survey_first boolean not null default false;
update public.services set survey_first = true
 where code in ('el_house_rewiring', 'el_commercial', 'pl_house_pipe_replace', 'pl_bathroom_replumb',
                'pl_bathroom_waterproofing', 'cp_modular_kitchen', 'cp_modular_wardrobe', 'cp_false_ceiling',
                'cp_wooden_flooring', 'cp_custom_furniture');

-- ---------------------------------------------------------------------------
-- Parts and their prices
-- ---------------------------------------------------------------------------
create table public.parts (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9_]{2,60}$'),
  trade public.trade not null,
  name_en text not null,
  name_hi text not null,
  guarantee_days smallint not null default 30 check (guarantee_days between 0 and 365),
  sort_order integer not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create index parts_trade_idx on public.parts (trade, sort_order);

create table public.part_rate_card (
  part_id uuid not null references public.parts (id) on delete cascade,
  city_tier smallint not null check (city_tier between 1 and 3),
  price_paise integer not null check (price_paise >= 0),
  primary key (part_id, city_tier)
);

revoke all on public.parts, public.part_rate_card from anon, authenticated;
grant select on public.parts, public.part_rate_card to authenticated;
alter table public.parts enable row level security;
alter table public.part_rate_card enable row level security;
create policy "Signed-in users read active parts" on public.parts
  for select to authenticated using (is_active or (select private.is_staff()));
create policy "Signed-in users read part prices" on public.part_rate_card
  for select to authenticated using (true);

with p (code, trade, name_en, name_hi, guarantee_days, sort_order, t1, t2, t3) as (
  values
    ('el_p_fan_capacitor', 'electrical', 'Fan capacitor', 'पंखे का कैपेसिटर', 90, 1, 70, 60, 50),
    ('el_p_fan_regulator', 'electrical', 'Fan regulator', 'पंखे का रेगुलेटर', 90, 2, 220, 180, 150),
    ('el_p_fan_bearing', 'electrical', 'Fan bearing set', 'पंखे के बेयरिंग', 90, 3, 150, 120, 100),
    ('el_p_switch_6a', 'electrical', 'Switch (6A)', 'स्विच (6A)', 90, 4, 45, 35, 30),
    ('el_p_socket_6a', 'electrical', 'Socket (6A)', 'सॉकेट (6A)', 90, 5, 70, 55, 45),
    ('el_p_socket_16a', 'electrical', 'Socket (16A)', 'सॉकेट (16A)', 90, 6, 120, 95, 80),
    ('el_p_mcb_16a', 'electrical', 'MCB 16A (single pole)', 'MCB 16A (सिंगल पोल)', 180, 7, 260, 220, 190),
    ('el_p_mcb_32a', 'electrical', 'MCB 32A (double pole)', 'MCB 32A (डबल पोल)', 180, 8, 650, 560, 480),
    ('el_p_bulb_holder', 'electrical', 'Bulb holder', 'बल्ब होल्डर', 30, 9, 35, 30, 25),
    ('el_p_led_bulb', 'electrical', 'LED bulb 9W', 'LED बल्ब 9W', 180, 10, 110, 90, 80),
    ('el_p_led_tube', 'electrical', 'LED tubelight 20W', 'LED ट्यूबलाइट 20W', 180, 11, 450, 380, 320),
    ('el_p_wire_1_5', 'electrical', 'Wire 1.5 mm (per metre)', 'तार 1.5 mm (प्रति मीटर)', 180, 12, 28, 24, 20),
    ('el_p_wire_2_5', 'electrical', 'Wire 2.5 mm (per metre)', 'तार 2.5 mm (प्रति मीटर)', 180, 13, 42, 36, 30),
    ('el_p_doorbell', 'electrical', 'Doorbell unit', 'डोरबेल यूनिट', 90, 14, 380, 320, 260),
    ('el_p_earth_kit', 'electrical', 'Earthing rod kit', 'अर्थिंग रॉड किट', 365, 15, 1800, 1500, 1250),
    ('pl_p_tap_cartridge', 'plumbing', 'Tap cartridge', 'नल का कार्ट्रिज', 90, 1, 180, 150, 120),
    ('pl_p_basin_tap', 'plumbing', 'Basin tap (standard)', 'बेसिन नल (स्टैंडर्ड)', 180, 2, 450, 380, 320),
    ('pl_p_flush_valve', 'plumbing', 'Flush valve', 'फ़्लश वाल्व', 180, 3, 650, 550, 480),
    ('pl_p_float_valve', 'plumbing', 'Float valve', 'फ़्लोट वाल्व', 90, 4, 220, 180, 150),
    ('pl_p_washer_set', 'plumbing', 'Washer / O-ring set', 'वॉशर / O-रिंग सेट', 30, 5, 40, 30, 25),
    ('pl_p_shower_head', 'plumbing', 'Shower head', 'शावर हेड', 90, 6, 380, 320, 270),
    ('pl_p_angle_cock', 'plumbing', 'Angle cock', 'एंगल कॉक', 90, 7, 190, 160, 135),
    ('pl_p_cpvc_pipe', 'plumbing', 'CPVC pipe (per metre)', 'CPVC पाइप (प्रति मीटर)', 365, 8, 140, 120, 100),
    ('pl_p_waste_trap', 'plumbing', 'PVC waste trap', 'PVC वेस्ट ट्रैप', 90, 9, 260, 220, 180),
    ('cp_p_hinge_set', 'carpentry', 'Door hinge set', 'दरवाज़े के कब्ज़े (सेट)', 90, 1, 160, 130, 110),
    ('cp_p_mortise_lock', 'carpentry', 'Mortise lock', 'मोर्टिज़ लॉक', 365, 2, 950, 800, 680),
    ('cp_p_handle_set', 'carpentry', 'Door handle set', 'दरवाज़े का हैंडल (सेट)', 180, 3, 380, 320, 270),
    ('cp_p_drawer_channel', 'carpentry', 'Drawer channel (pair)', 'दराज़ चैनल (जोड़ी)', 180, 4, 280, 230, 190),
    ('cp_p_tower_bolt', 'carpentry', 'Tower bolt', 'टावर बोल्ट', 90, 5, 90, 70, 60)
), ins as (
  insert into public.parts (code, trade, name_en, name_hi, guarantee_days, sort_order)
  select code, trade::public.trade, name_en, name_hi, guarantee_days::smallint, sort_order from p
  on conflict (code) do nothing
  returning id, code
)
insert into public.part_rate_card (part_id, city_tier, price_paise)
select ins.id, t.tier, (case t.tier when 1 then p.t1 when 2 then p.t2 else p.t3 end) * 100
  from ins
  join p on p.code = ins.code
 cross join (values (1), (2), (3)) as t (tier);

-- ---------------------------------------------------------------------------
-- Quote parts and the new case columns
-- ---------------------------------------------------------------------------
alter table public.cases
  add column parts_total_paise integer not null default 0 check (parts_total_paise >= 0),
  add column advice_only boolean not null default false;

create table public.quote_parts (
  case_id uuid not null references public.cases (id) on delete cascade,
  part_id uuid not null references public.parts (id) on delete restrict,
  quantity smallint not null check (quantity between 1 and 10),
  unit_price_paise integer not null check (unit_price_paise >= 0),
  created_at timestamptz not null default now(),
  primary key (case_id, part_id)
);
comment on table public.quote_parts is 'Part lines of a quote. Written only by submit_quote; the price comes from part_rate_card.';

revoke all on public.quote_parts from anon, authenticated;
grant select on public.quote_parts to authenticated;
alter table public.quote_parts enable row level security;
create policy "Customer, assigned pro and staff read quote parts" on public.quote_parts
  for select to authenticated
  using (
    (select private.is_staff())
    or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
    or exists (
      select 1 from public.jobs j
       where j.case_id = quote_parts.case_id and j.pro_id = (select auth.uid()) and j.status <> 'cancelled'
    )
  );

-- ---------------------------------------------------------------------------
-- Pro: services and parts allowed on this job's quote
-- ---------------------------------------------------------------------------
create or replace function public.pro_quote_options(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
  v_factor_survey numeric := (select value::numeric from private.settings where key = 'quote_max_factor_survey');
begin
  select c.* into v_case
    from public.jobs j join public.cases c on c.id = j.case_id
   where j.id = p_job_id and j.pro_id = auth.uid() and j.status <> 'cancelled';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'service_id', s.id,
             'code', s.code,
             'job_type', s.job_type,
             'name_en', s.name_en,
             'name_hi', s.name_hi,
             'category_en', cat.name_en,
             'category_hi', cat.name_hi,
             'min_paise', rc.price_paise,
             'max_paise', case when s.job_type = 'after_inspection'
                               then floor(rc.price_paise * case when s.survey_first then v_factor_survey else v_factor end)::int
                               else rc.price_paise end
           ) order by (s.job_type <> 'after_inspection'), cat.sort_order, s.sort_order)
      from public.services s
      join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_case.city_tier
      left join public.service_categories cat on cat.id = s.category_id
     where s.trade = v_case.trade
       and s.is_active
       and coalesce(cat.is_active, true)
       and s.job_type in ('quick_fix', 'after_inspection')
  ), '[]'::jsonb);
end;
$$;

create function public.pro_quote_parts(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
begin
  select c.* into v_case
    from public.jobs j join public.cases c on c.id = j.case_id
   where j.id = p_job_id and j.pro_id = auth.uid() and j.status <> 'cancelled';
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'part_id', pt.id,
             'code', pt.code,
             'name_en', pt.name_en,
             'name_hi', pt.name_hi,
             'price_paise', pr.price_paise,
             'guarantee_days', pt.guarantee_days
           ) order by pt.sort_order)
      from public.parts pt
      join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = v_case.city_tier
     where pt.trade = v_case.trade and pt.is_active
  ), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: send (or revise) the quote, now with part lines.
--   p_items: [{"service_id": uuid, "quantity": 1-10, "unit_price_paise": int}]   (labour, 1-15 lines)
--   p_parts: [{"part_id": uuid, "quantity": 1-10}]                               (0-10 lines; price is the list price)
-- Errors: not_found, invalid_step, invalid_items, price_out_of_range.
-- ---------------------------------------------------------------------------
drop function public.submit_quote(uuid, jsonb, text);

create function public.submit_quote(p_job_id uuid, p_items jsonb, p_note text default null, p_parts jsonb default '[]'::jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_factor numeric := (select value::numeric from private.settings where key = 'quote_max_factor');
  v_factor_survey numeric := (select value::numeric from private.settings where key = 'quote_max_factor_survey');
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_rows int;
  v_distinct int;
  v_matched int;
  v_bad_qty int;
  v_bad_price int;
  v_total bigint;
  v_part_rows int;
  v_part_distinct int;
  v_part_matched int;
  v_part_bad int;
  v_parts_total bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_job.status <> 'started' or v_case.job_type <> 'diagnose_and_fix'
     or v_case.status not in ('inspected', 'quoted', 'approved') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) not between 1 and 15
     or p_parts is null or jsonb_typeof(p_parts) <> 'array'
     or jsonb_array_length(p_parts) > 10
     or (v_note is not null and char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'service_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
        or coalesce(e ->> 'unit_price_paise', '') !~ '^[0-9]{1,9}$'
  ) or exists (
    select 1 from jsonb_array_elements(p_parts) e
     where jsonb_typeof(e) <> 'object'
        or coalesce(e ->> 'part_id', '') !~ '^[0-9a-fA-F-]{36}$'
        or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  with req as (
    select (e ->> 'service_id')::uuid as service_id,
           (e ->> 'quantity')::int as quantity,
           (e ->> 'unit_price_paise')::int as price
      from jsonb_array_elements(p_items) e
  )
  select count(*),
         count(distinct r.service_id),
         count(rc.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         count(*) filter (where rc.price_paise is not null and (
           r.price < rc.price_paise
           or r.price > case when s.job_type = 'after_inspection'
                             then floor(rc.price_paise * case when s.survey_first then v_factor_survey else v_factor end)
                             else rc.price_paise end
         )),
         coalesce(sum(r.price::bigint * r.quantity), 0)
    into v_rows, v_distinct, v_matched, v_bad_qty, v_bad_price, v_total
    from req r
    left join public.services s
      on s.id = r.service_id and s.is_active and s.trade = v_case.trade
     and s.job_type in ('quick_fix', 'after_inspection')
     and not exists (select 1 from public.service_categories cat where cat.id = s.category_id and not cat.is_active)
    left join public.rate_card rc on rc.service_id = s.id and rc.city_tier = v_case.city_tier;

  if v_distinct <> v_rows or v_matched <> v_rows or v_bad_qty > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  if v_bad_price > 0 then
    raise exception using errcode = 'P0001', message = 'price_out_of_range';
  end if;

  with req as (
    select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
      from jsonb_array_elements(p_parts) e
  )
  select count(*),
         count(distinct r.part_id),
         count(pr.price_paise),
         count(*) filter (where r.quantity not between 1 and 10),
         coalesce(sum(pr.price_paise::bigint * r.quantity), 0)
    into v_part_rows, v_part_distinct, v_part_matched, v_part_bad, v_parts_total
    from req r
    left join public.parts pt on pt.id = r.part_id and pt.is_active and pt.trade = v_case.trade
    left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = v_case.city_tier;

  if v_part_distinct <> v_part_rows or v_part_matched <> v_part_rows or v_part_bad > 0 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  delete from public.quote_items where case_id = v_case.id;
  insert into public.quote_items (case_id, service_id, quantity, unit_price_paise)
  select v_case.id, (e ->> 'service_id')::uuid, (e ->> 'quantity')::int, (e ->> 'unit_price_paise')::int
    from jsonb_array_elements(p_items) e;

  delete from public.quote_parts where case_id = v_case.id;
  insert into public.quote_parts (case_id, part_id, quantity, unit_price_paise)
  select v_case.id, r.part_id, r.quantity, pr.price_paise
    from (select (e ->> 'part_id')::uuid as part_id, (e ->> 'quantity')::int as quantity
            from jsonb_array_elements(p_parts) e) r
    join public.part_rate_card pr on pr.part_id = r.part_id and pr.city_tier = v_case.city_tier;

  update public.cases
     set status = 'quoted',
         quote_total_paise = v_total + v_parts_total,
         parts_total_paise = v_parts_total,
         advice_only = false,
         quote_note = v_note,
         quoted_at = now(),
         quote_decided_at = null
   where id = v_case.id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Pro: nothing to fix, only advice. Ends the visit; the customer pays the visit fee and keeps the note.
-- Errors: not_found, invalid_step, invalid_items.
-- ---------------------------------------------------------------------------
create function public.submit_advice(p_job_id uuid, p_note text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_visit_fee bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;
  if v_job.status <> 'started' or v_case.job_type <> 'diagnose_and_fix'
     or v_case.status not in ('inspected', 'quoted') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if v_note is null or char_length(v_note) < 3 or char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  select coalesce(sum(unit_price_paise::bigint * quantity), 0) into v_visit_fee
    from public.case_items where case_id = v_case.id;
  delete from public.quote_items where case_id = v_case.id;
  delete from public.quote_parts where case_id = v_case.id;

  update public.cases
     set status = 'closed',
         advice_only = true,
         quote_note = v_note,
         quote_total_paise = null,
         parts_total_paise = 0,
         quoted_at = now(),
         quote_decided_at = now(),
         estimate_paise = v_visit_fee
   where id = v_case.id;
  update public.jobs set status = 'work_done', work_done_at = now() where id = p_job_id;
  update public.job_extensions set status = 'expired', decided_at = now()
   where job_id = p_job_id and status = 'pending';
end;
$$;

revoke execute on function public.pro_quote_options(uuid), public.pro_quote_parts(uuid),
  public.submit_quote(uuid, jsonb, text, jsonb), public.submit_advice(uuid, text) from public, anon;
grant execute on function public.pro_quote_options(uuid), public.pro_quote_parts(uuid),
  public.submit_quote(uuid, jsonb, text, jsonb), public.submit_advice(uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Pro jobs: as before, plus the part lines of the quote and whether the visit ended with advice only.
-- ---------------------------------------------------------------------------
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
