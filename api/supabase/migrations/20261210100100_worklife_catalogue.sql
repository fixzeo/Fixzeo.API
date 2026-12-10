-- WorkLife catalogue, part 2 of 2: categories, every service of the WorkLife Service Catalogue v2.0
-- with its Tier 1 / 2 / 3 labour price, and the admin switches that show or hide them in the customer app.
--
--   * service_categories groups services inside a trade ("Fans", "Lights", "After inspection", ...).
--   * A service shows in the app only when it is active AND its category is active. Staff switch either
--     with admin_set_service_active() / admin_set_category_active() (the admin app's Services page).
--   * Direct services are quick_fix. Each trade has one Rs 99 inspection visit (diagnose_and_fix) and a
--     list of after_inspection services with fixed prices the expert picks from after the visit.
--   * The earlier launch services are switched off (not deleted: old bookings still point at them).
--     Staff can switch any of them back on.
--
-- Safe to run more than once: existing rows are left as they are, so prices and switches changed
-- later in the admin app are never overwritten.

-- ---------------------------------------------------------------------------
-- Categories
-- ---------------------------------------------------------------------------
create table public.service_categories (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9_]{2,60}$'),
  trade public.trade not null,
  name_en text not null,
  name_hi text not null,
  sort_order integer not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create index service_categories_trade_idx on public.service_categories (trade, sort_order);

alter table public.services
  add column category_id uuid references public.service_categories (id) on delete set null,
  add column description_en text,
  add column description_hi text;
create index services_category_idx on public.services (category_id);

revoke all on public.service_categories from anon, authenticated;
grant select on public.service_categories to anon, authenticated;
alter table public.service_categories enable row level security;

create policy "Active categories are public" on public.service_categories
  for select to anon, authenticated using (is_active or (select private.is_staff()));

-- Services a customer has booked stay readable (booking history shows their names) even when hidden.
create function private.is_own_booked_service(p_service_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from public.case_items ci
      join public.cases c on c.id = ci.case_id
     where ci.service_id = p_service_id and c.customer_id = (select auth.uid())
  );
$$;
-- The services policy also applies to anon (prices are shown before login), so anon may run it too;
-- without a signed-in user it is always false.
revoke execute on function private.is_own_booked_service(uuid) from public;
grant execute on function private.is_own_booked_service(uuid) to anon, authenticated;

-- A service is visible when it is active and its category (if any) is active.
drop policy "Active services are public" on public.services;
create policy "Visible services are public" on public.services
  for select to anon, authenticated
  using (
    (is_active and (category_id is null
                    or exists (select 1 from public.service_categories c where c.id = category_id and c.is_active)))
    or (select private.is_staff())
    or (select private.is_own_booked_service(id))
  );

-- book_case() runs as definer and only checks services.is_active: also refuse services whose
-- category is switched off.
create function private.check_case_item_visible()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if exists (
    select 1
      from public.services s
      join public.service_categories c on c.id = s.category_id
     where s.id = new.service_id and not c.is_active
  ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  return new;
end;
$$;

create trigger case_items_visible before insert on public.case_items
  for each row execute function private.check_case_item_visible();

-- ---------------------------------------------------------------------------
-- Admin switches (staff only)
-- ---------------------------------------------------------------------------
create function public.admin_set_service_active(p_service_id uuid, p_active boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = '42501', message = 'not_staff';
  end if;
  update public.services set is_active = p_active where id = p_service_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

create function public.admin_set_category_active(p_category_id uuid, p_active boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = '42501', message = 'not_staff';
  end if;
  update public.service_categories set is_active = p_active where id = p_category_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

revoke execute on function public.admin_set_service_active(uuid, boolean) from public, anon;
revoke execute on function public.admin_set_category_active(uuid, boolean) from public, anon;
grant execute on function public.admin_set_service_active(uuid, boolean) to authenticated;
grant execute on function public.admin_set_category_active(uuid, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- The earlier launch services: switched off, kept for old bookings.
-- ---------------------------------------------------------------------------
update public.services set is_active = false
 where category_id is null
   and code in (
     'tap_repair',
     'basin_blockage',
     'toilet_blockage',
     'flush_tank_repair',
     'jet_spray_install',
     'geyser_install',
     'geyser_repair',
     'drain_blockage',
     'water_pump_repair',
     'tank_cleaning_1000l',
     'pipe_joint_leak',
     'waste_pipe_leak',
     'ceiling_fan_repair',
     'fan_install',
     'switch_socket_replace',
     'switchboard_repair',
     'mcb_fuse_problem',
     'light_install',
     'room_no_power',
     'tv_wall_mount',
     'inverter_install',
     'doorbell',
     'door_lock_install',
     'door_alignment',
     'curtain_rod',
     'shelf_install',
     'bed_assembly_double',
     'wall_drilling',
     'grout_refill',
     'silicone_reseal',
     'leak_detective_visit',
     'electrical_health_check',
     'plumbing_diagnosis'
   );

-- ---------------------------------------------------------------------------
-- Catalogue data (WorkLife Service Catalogue v2.0). Prices in rupees, labour only.
-- ---------------------------------------------------------------------------
insert into public.service_categories (code, trade, name_en, name_hi, sort_order)
values
  ('el_fans', 'electrical', 'Fans', 'पंखे', 10),
  ('el_lights', 'electrical', 'Lights', 'लाइटें', 20),
  ('el_security_power', 'electrical', 'Doorbell, security & power', 'डोरबेल, सुरक्षा और पावर', 30),
  ('el_inspection', 'electrical', 'After inspection', 'जांच के बाद', 90),
  ('pl_tap_basin', 'plumbing', 'Tap & basin', 'नल और बेसिन', 10),
  ('pl_toilet_shower', 'plumbing', 'Toilet, shower & geyser', 'टॉयलेट, शावर और गीज़र', 20),
  ('pl_drain_pump', 'plumbing', 'Drainage, pump & fittings', 'नाली, मोटर और फ़िटिंग', 30),
  ('pl_inspection', 'plumbing', 'After inspection', 'जांच के बाद', 90),
  ('cp_door_window', 'carpentry', 'Door & window', 'दरवाज़ा और खिड़की', 10),
  ('cp_furniture_wall', 'carpentry', 'Furniture repair & wall fittings', 'फ़र्नीचर रिपेयर और दीवार फ़िटिंग', 20),
  ('cp_inspection', 'carpentry', 'After inspection', 'जांच के बाद', 90),
  ('fa_bed_wardrobe', 'furniture_assembly', 'Bed & wardrobe', 'बेड और अलमारी', 10),
  ('fa_sofa_table', 'furniture_assembly', 'Sofa, table & chair', 'सोफ़ा, टेबल और कुर्सी', 20),
  ('fa_storage_special', 'furniture_assembly', 'Storage, kids & special', 'स्टोरेज, बच्चों का और खास', 30),
  ('fa_inspection', 'furniture_assembly', 'After inspection', 'जांच के बाद', 90)
on conflict (code) do nothing;

with s (code, category, job_type, name_en, name_hi, unit_en, unit_hi, description_en, description_hi, sort_order, t1, t2, t3) as (
  values
    ('el_ceiling_fan_install', 'el_fans', 'quick_fix', 'Ceiling fan installation', 'छत का पंखा लगाना', null::text, null::text, null::text, null::text, 1001, 149, 119, 89),
    ('el_ceiling_fan_dead', 'el_fans', 'quick_fix', 'Ceiling fan not working', 'छत का पंखा नहीं चल रहा', null::text, null::text, null::text, null::text, 1002, 169, 129, 99),
    ('el_fan_slow_noise', 'el_fans', 'quick_fix', 'Fan slow / making noise', 'पंखा धीमा / आवाज़ कर रहा', null::text, null::text, null::text, null::text, 1003, 149, 119, 89),
    ('el_fan_regulator', 'el_fans', 'quick_fix', 'Fan regulator not working', 'पंखे का रेगुलेटर खराब', null::text, null::text, null::text, null::text, 1004, 89, 69, 49),
    ('el_exhaust_fan_install', 'el_fans', 'quick_fix', 'Exhaust fan installation', 'एग्ज़ॉस्ट फ़ैन लगाना', null::text, null::text, null::text, null::text, 1005, 149, 119, 89),
    ('el_exhaust_fan_repair', 'el_fans', 'quick_fix', 'Exhaust fan not working', 'एग्ज़ॉस्ट फ़ैन नहीं चल रहा', null::text, null::text, null::text, null::text, 1006, 119, 89, 69),
    ('el_table_fan_repair', 'el_fans', 'quick_fix', 'Table / wall fan repair', 'टेबल / वॉल फ़ैन रिपेयर', null::text, null::text, null::text, null::text, 1007, 99, 79, 59),
    ('el_light_not_working', 'el_lights', 'quick_fix', 'Light not working', 'लाइट नहीं जल रही', null::text, null::text, null::text, null::text, 2001, 99, 79, 59),
    ('el_light_fitting', 'el_lights', 'quick_fix', 'Light fitting installation', 'लाइट फ़िटिंग लगाना', null::text, null::text, null::text, null::text, 2002, 119, 89, 69),
    ('el_tubelight', 'el_lights', 'quick_fix', 'Tubelight repair / installation', 'ट्यूबलाइट रिपेयर / लगाना', null::text, null::text, null::text, null::text, 2003, 89, 69, 49),
    ('el_bulb_replace', 'el_lights', 'quick_fix', 'Bulb replacement', 'बल्ब बदलना', null::text, null::text, null::text, null::text, 2004, 49, 39, 29),
    ('el_ceiling_light', 'el_lights', 'quick_fix', 'Ceiling light installation', 'सीलिंग लाइट लगाना', null::text, null::text, null::text, null::text, 2005, 79, 59, 49),
    ('el_chandelier', 'el_lights', 'quick_fix', 'Fancy light / chandelier installation', 'फ़ैंसी लाइट / झूमर लगाना', null::text, null::text, null::text, null::text, 2006, 349, 249, 179),
    ('el_doorbell_repair', 'el_security_power', 'quick_fix', 'Doorbell not working', 'डोरबेल नहीं बज रही', null::text, null::text, null::text, null::text, 3001, 99, 79, 59),
    ('el_doorbell_install', 'el_security_power', 'quick_fix', 'Doorbell installation', 'डोरबेल लगाना', null::text, null::text, null::text, null::text, 3002, 89, 69, 49),
    ('el_video_doorbell', 'el_security_power', 'quick_fix', 'Video doorbell installation', 'वीडियो डोरबेल लगाना', null::text, null::text, null::text, null::text, 3003, 449, 349, 249),
    ('el_cctv_install', 'el_security_power', 'quick_fix', 'CCTV installation', 'CCTV कैमरा लगाना', null::text, null::text, null::text, null::text, 3004, 249, 189, 139),
    ('el_inverter_repair', 'el_security_power', 'quick_fix', 'Inverter not working', 'इन्वर्टर नहीं चल रहा', null::text, null::text, null::text, null::text, 3005, 199, 149, 99),
    ('el_inverter_install', 'el_security_power', 'quick_fix', 'Inverter installation', 'इन्वर्टर लगाना', null::text, null::text, null::text, null::text, 3006, 349, 249, 179),
    ('el_inverter_service', 'el_security_power', 'quick_fix', 'Inverter servicing', 'इन्वर्टर सर्विसिंग', null::text, null::text, null::text, null::text, 3007, 199, 149, 99),
    ('el_tv_mount', 'el_security_power', 'quick_fix', 'TV wall mount / installation', 'TV दीवार पर लगाना', null::text, null::text, null::text, null::text, 3008, 249, 179, 129),
    ('el_home_theatre', 'el_security_power', 'quick_fix', 'Home theatre installation', 'होम थिएटर लगाना', null::text, null::text, null::text, null::text, 3009, 169, 129, 89),
    ('el_stabiliser', 'el_security_power', 'quick_fix', 'Stabiliser installation', 'स्टेबलाइज़र लगाना', null::text, null::text, null::text, null::text, 3010, 119, 89, 69),
    ('el_inspection_visit', 'el_inspection', 'diagnose_and_fix', 'Electrician inspection visit', 'इलेक्ट्रीशियन जांच विज़िट', null::text, null::text, 'Expert visits, finds the problem and shows a fixed price in the app. Rs 99 is waived if you book the work.'::text, 'एक्सपर्ट आकर समस्या देखेगा और ऐप में तय कीमत दिखाएगा। काम बुक करने पर ₹99 माफ़।'::text, 9001, 99, 99, 99),
    ('el_short_circuit', 'el_inspection', 'after_inspection', 'Short circuit / MCB fault', 'शॉर्ट सर्किट / MCB खराबी', null::text, null::text, 'Traces and fixes the tripping cause. Replaces the MCB if needed.'::text, 'ट्रिपिंग की वजह ढूंढकर ठीक करना। ज़रूरत हो तो MCB बदलना।'::text, 9002, 299, 229, 169),
    ('el_socket_board_repair', 'el_inspection', 'after_inspection', 'Socket / switchboard repair', 'सॉकेट / स्विचबोर्ड रिपेयर', null::text, null::text, 'Repairs or replaces a faulty socket, switchboard or the wiring behind it.'::text, 'खराब सॉकेट, स्विचबोर्ड या उसके पीछे की वायरिंग ठीक करना या बदलना।'::text, 9003, 199, 149, 109),
    ('el_room_no_power', 'el_inspection', 'after_inspection', 'Single room no power', 'एक कमरे में बिजली नहीं', null::text, null::text, 'Finds the fault in the circuit or distribution and restores power.'::text, 'सर्किट या डिस्ट्रीब्यूशन की खराबी ढूंढकर बिजली चालू करना।'::text, 9004, 249, 189, 139),
    ('el_room_rewiring', 'el_inspection', 'after_inspection', 'Room rewiring', 'कमरे की नई वायरिंग', null::text, null::text, 'Full rewiring of one room, including all points and channels.'::text, 'एक कमरे की पूरी नई वायरिंग, सभी पॉइंट और चैनल समेत।'::text, 9005, 1499, 1099, 799),
    ('el_house_rewiring', 'el_inspection', 'after_inspection', 'Full house rewiring', 'पूरे घर की नई वायरिंग', null::text, null::text, 'Complete rewiring of all rooms. Price shown is the starting rate.'::text, 'सभी कमरों की पूरी नई वायरिंग। दिखाई गई कीमत शुरुआती है।'::text, 9006, 3999, 2999, 1999),
    ('el_phase_problem', 'el_inspection', 'after_inspection', 'Phase / power problem', 'फ़ेज़ / पावर की समस्या', null::text, null::text, 'Diagnoses a single-phase issue or load imbalance across the home.'::text, 'सिंगल फ़ेज़ या पूरे घर में लोड असंतुलन की जांच और सुधार।'::text, 9007, 399, 299, 219),
    ('el_earthing', 'el_inspection', 'after_inspection', 'Earthing fault repair', 'अर्थिंग की खराबी ठीक करना', null::text, null::text, 'Checks and fixes improper earthing to remove shock risk.'::text, 'गलत अर्थिंग जांचकर ठीक करना, करंट का खतरा खत्म।'::text, 9008, 349, 269, 199),
    ('el_underground_cable', 'el_inspection', 'after_inspection', 'Underground cable fault', 'ज़मीन के नीचे केबल की खराबी', null::text, null::text, 'Locates and repairs a buried cable break with testing tools.'::text, 'टेस्टिंग टूल से ज़मीन में दबी टूटी केबल ढूंढकर ठीक करना।'::text, 9009, 799, 599, 449),
    ('el_meter_box', 'el_inspection', 'after_inspection', 'Meter box complete repair', 'मीटर बॉक्स की पूरी मरम्मत', null::text, null::text, 'Full distribution board check, repair or upgrade.'::text, 'डिस्ट्रीब्यूशन बोर्ड की पूरी जांच, मरम्मत या अपग्रेड।'::text, 9010, 599, 449, 329),
    ('el_home_automation', 'el_inspection', 'after_inspection', 'Home automation setup', 'होम ऑटोमेशन सेटअप', null::text, null::text, 'Smart switches, hubs and scheduled lighting, fully installed.'::text, 'स्मार्ट स्विच, हब और टाइमर वाली लाइटें, पूरी फ़िटिंग।'::text, 9011, 1499, 1099, 799),
    ('el_ev_solar', 'el_inspection', 'after_inspection', 'EV / solar wiring', 'EV / सोलर वायरिंग', null::text, null::text, 'Dedicated circuit for an EV charger or solar panel connection.'::text, 'EV चार्जर या सोलर पैनल के लिए अलग सर्किट।'::text, 9012, 999, 749, 549),
    ('el_audit', 'el_inspection', 'after_inspection', 'Complete electrical audit', 'पूरा इलेक्ट्रिकल ऑडिट', null::text, null::text, 'Full home safety inspection with a digital report.'::text, 'पूरे घर की सुरक्षा जांच और डिजिटल रिपोर्ट।'::text, 9013, 499, 379, 279),
    ('el_generator_ups', 'el_inspection', 'after_inspection', 'Generator / UPS connection', 'जनरेटर / UPS कनेक्शन', null::text, null::text, 'Changeover switch or UPS bypass circuit setup.'::text, 'चेंजओवर स्विच या UPS बायपास सर्किट लगाना।'::text, 9014, 699, 529, 389),
    ('el_commercial', 'el_inspection', 'after_inspection', 'Office / shop electrical', 'ऑफ़िस / दुकान का बिजली काम', null::text, null::text, 'Commercial wiring, heavy sockets and dedicated circuits.'::text, 'कमर्शियल वायरिंग, हैवी सॉकेट और अलग सर्किट।'::text, 9015, 1999, 1499, 999),
    ('pl_tap_leak', 'pl_tap_basin', 'quick_fix', 'Tap leaking / dripping', 'नल टपक रहा है', null::text, null::text, null::text, null::text, 1001, 89, 69, 49),
    ('pl_tap_not_working', 'pl_tap_basin', 'quick_fix', 'Tap not working', 'नल नहीं चल रहा', null::text, null::text, null::text, null::text, 1002, 89, 69, 49),
    ('pl_tap_install', 'pl_tap_basin', 'quick_fix', 'Tap installation / replacement', 'नल लगाना / बदलना', null::text, null::text, null::text, null::text, 1003, 89, 69, 49),
    ('pl_basin_leak', 'pl_tap_basin', 'quick_fix', 'Basin leaking', 'बेसिन लीक हो रहा', null::text, null::text, null::text, null::text, 1004, 89, 69, 49),
    ('pl_basin_blocked', 'pl_tap_basin', 'quick_fix', 'Basin blocked', 'बेसिन जाम', null::text, null::text, null::text, null::text, 1005, 149, 119, 89),
    ('pl_basin_install', 'pl_tap_basin', 'quick_fix', 'Basin installation', 'बेसिन लगाना', null::text, null::text, null::text, null::text, 1006, 299, 219, 159),
    ('pl_kitchen_sink_blocked', 'pl_tap_basin', 'quick_fix', 'Kitchen sink blocked', 'किचन सिंक जाम', null::text, null::text, null::text, null::text, 1007, 149, 119, 89),
    ('pl_kitchen_sink_install', 'pl_tap_basin', 'quick_fix', 'Kitchen sink installation', 'किचन सिंक लगाना', null::text, null::text, null::text, null::text, 1008, 299, 219, 159),
    ('pl_toilet_blocked', 'pl_toilet_shower', 'quick_fix', 'Toilet blocked / not flushing', 'टॉयलेट जाम / फ़्लश नहीं हो रहा', null::text, null::text, null::text, null::text, 2001, 149, 119, 89),
    ('pl_flush_repair', 'pl_toilet_shower', 'quick_fix', 'Flush not working / slow', 'फ़्लश खराब / धीमा', null::text, null::text, null::text, null::text, 2002, 119, 89, 69),
    ('pl_toilet_leak', 'pl_toilet_shower', 'quick_fix', 'Toilet leaking from bottom', 'टॉयलेट नीचे से लीक', null::text, null::text, null::text, null::text, 2003, 199, 149, 109),
    ('pl_jet_spray_repair', 'pl_toilet_shower', 'quick_fix', 'Jet spray not working', 'जेट स्प्रे नहीं चल रहा', null::text, null::text, null::text, null::text, 2004, 89, 69, 49),
    ('pl_jet_spray_install', 'pl_toilet_shower', 'quick_fix', 'Jet spray installation', 'जेट स्प्रे लगाना', null::text, null::text, null::text, null::text, 2005, 89, 69, 49),
    ('pl_toilet_seat', 'pl_toilet_shower', 'quick_fix', 'Toilet seat installation', 'टॉयलेट सीट लगाना', null::text, null::text, null::text, null::text, 2006, 89, 69, 49),
    ('pl_shower_repair', 'pl_toilet_shower', 'quick_fix', 'Shower not working', 'शावर नहीं चल रहा', null::text, null::text, null::text, null::text, 2007, 89, 69, 49),
    ('pl_shower_install', 'pl_toilet_shower', 'quick_fix', 'Shower installation', 'शावर लगाना', null::text, null::text, null::text, null::text, 2008, 89, 69, 49),
    ('pl_shower_leak', 'pl_toilet_shower', 'quick_fix', 'Shower leaking', 'शावर लीक हो रहा', null::text, null::text, null::text, null::text, 2009, 119, 89, 69),
    ('pl_geyser_repair', 'pl_toilet_shower', 'quick_fix', 'Geyser not working / leaking', 'गीज़र खराब / लीक', null::text, null::text, null::text, null::text, 2010, 299, 219, 159),
    ('pl_geyser_install', 'pl_toilet_shower', 'quick_fix', 'Geyser installation', 'गीज़र लगाना', null::text, null::text, null::text, null::text, 2011, 299, 219, 159),
    ('pl_drain_blocked', 'pl_drain_pump', 'quick_fix', 'Drain blocked', 'नाली जाम', null::text, null::text, null::text, null::text, 3001, 149, 119, 89),
    ('pl_drain_cleaning', 'pl_drain_pump', 'quick_fix', 'Drain cleaning', 'नाली की सफ़ाई', null::text, null::text, null::text, null::text, 3002, 199, 149, 109),
    ('pl_tank_cleaning', 'pl_drain_pump', 'quick_fix', 'Water tank cleaning', 'पानी की टंकी की सफ़ाई', null::text, null::text, null::text, null::text, 3003, 449, 349, 249),
    ('pl_pump_repair', 'pl_drain_pump', 'quick_fix', 'Water pump not working', 'पानी की मोटर नहीं चल रही', null::text, null::text, null::text, null::text, 3004, 279, 199, 149),
    ('pl_pump_install', 'pl_drain_pump', 'quick_fix', 'Water pump installation', 'पानी की मोटर लगाना', null::text, null::text, null::text, null::text, 3005, 399, 299, 199),
    ('pl_ro_connection', 'pl_drain_pump', 'quick_fix', 'RO / water purifier connection', 'RO / वाटर प्यूरीफ़ायर कनेक्शन', null::text, null::text, null::text, null::text, 3006, 89, 69, 49),
    ('pl_washing_machine', 'pl_drain_pump', 'quick_fix', 'Washing machine water connection', 'वॉशिंग मशीन पानी कनेक्शन', null::text, null::text, null::text, null::text, 3007, 89, 69, 49),
    ('pl_soap_holder', 'pl_drain_pump', 'quick_fix', 'Soap holder installation', 'साबुनदानी लगाना', null::text, null::text, null::text, null::text, 3008, 89, 69, 49),
    ('pl_towel_holder', 'pl_drain_pump', 'quick_fix', 'Towel holder installation', 'तौलिया स्टैंड लगाना', null::text, null::text, null::text, null::text, 3009, 89, 69, 49),
    ('pl_inspection_visit', 'pl_inspection', 'diagnose_and_fix', 'Plumber inspection visit', 'प्लंबर जांच विज़िट', null::text, null::text, 'Expert visits, finds the problem and shows a fixed price in the app. Rs 99 is waived if you book the work.'::text, 'एक्सपर्ट आकर समस्या देखेगा और ऐप में तय कीमत दिखाएगा। काम बुक करने पर ₹99 माफ़।'::text, 9001, 99, 99, 99),
    ('pl_pipe_leak_visible', 'pl_inspection', 'after_inspection', 'Pipe leakage (visible)', 'पाइप लीकेज (दिखने वाला)', null::text, null::text, 'Repairs an exposed pipe joint or burst section. Labour only.'::text, 'खुले पाइप का जोड़ या फटा हिस्सा ठीक करना। सिर्फ़ मज़दूरी।'::text, 9002, 299, 229, 169),
    ('pl_concealed_leak', 'pl_inspection', 'after_inspection', 'Concealed pipe leakage', 'दीवार के अंदर पाइप लीकेज', null::text, null::text, 'Finds a leak behind the wall with a pressure test, then breaks, repairs and patches.'::text, 'प्रेशर टेस्ट से दीवार के अंदर लीक ढूंढकर तोड़ना, ठीक करना और भरना।'::text, 9003, 799, 599, 449),
    ('pl_underground_leak', 'pl_inspection', 'after_inspection', 'Underground pipe leak', 'ज़मीन के नीचे पाइप लीक', null::text, null::text, 'Detects and repairs a buried pipe with specialised tools.'::text, 'खास टूल से ज़मीन में दबे पाइप का लीक ढूंढकर ठीक करना।'::text, 9004, 1299, 999, 699),
    ('pl_house_pipe_replace', 'pl_inspection', 'after_inspection', 'Full house pipe replacement', 'पूरे घर के पाइप बदलना', null::text, null::text, 'GI to CPVC / UPVC conversion, all lines replaced.'::text, 'GI से CPVC / UPVC, सारी लाइनें बदलना।'::text, 9005, 4999, 3799, 2799),
    ('pl_indian_toilet', 'pl_inspection', 'after_inspection', 'Indian toilet installation', 'इंडियन टॉयलेट लगाना', null::text, null::text, 'Full Indian commode fitting including floor fixing.'::text, 'फ़र्श समेत इंडियन कमोड की पूरी फ़िटिंग।'::text, 9006, 699, 529, 389),
    ('pl_western_toilet', 'pl_inspection', 'after_inspection', 'Western toilet installation', 'वेस्टर्न टॉयलेट लगाना', null::text, null::text, 'Floor or wall mounted WC, full fitting and connection.'::text, 'फ़र्श या दीवार वाला WC, पूरी फ़िटिंग और कनेक्शन।'::text, 9007, 899, 699, 499),
    ('pl_concealed_cistern', 'pl_inspection', 'after_inspection', 'Concealed cistern installation', 'दीवार के अंदर फ़्लश टैंक लगाना', null::text, null::text, 'In-wall flush system; needs wall cutting and fitting.'::text, 'दीवार के अंदर फ़्लश सिस्टम, दीवार काटकर फ़िटिंग।'::text, 9008, 1299, 999, 699),
    ('pl_bathroom_replumb', 'pl_inspection', 'after_inspection', 'Full bathroom replumbing', 'पूरे बाथरूम की नई प्लंबिंग', null::text, null::text, 'All connections, pipes and fittings replaced in one bathroom.'::text, 'एक बाथरूम के सारे कनेक्शन, पाइप और फ़िटिंग बदलना।'::text, 9009, 2999, 2299, 1699),
    ('pl_pressure_fix', 'pl_inspection', 'after_inspection', 'Water pressure diagnosis and fix', 'पानी के प्रेशर की जांच और सुधार', null::text, null::text, 'Finds the cause of low pressure and fixes the pump, valve or pipe.'::text, 'कम प्रेशर की वजह ढूंढकर मोटर, वाल्व या पाइप ठीक करना।'::text, 9010, 499, 379, 279),
    ('pl_sewage_blockage', 'pl_inspection', 'after_inspection', 'Sewage / main drain blockage', 'सीवर / मेन नाली जाम', null::text, null::text, 'Clears the main sewage line by rodding or high-pressure jetting.'::text, 'रॉड या हाई-प्रेशर जेट से मेन सीवर लाइन खोलना।'::text, 9011, 999, 749, 549),
    ('pl_water_softener', 'pl_inspection', 'after_inspection', 'Water softener installation', 'वाटर सॉफ़्टनर लगाना', null::text, null::text, 'Fits and connects a water softening unit to the main line.'::text, 'मेन लाइन पर वाटर सॉफ़्टनर लगाना और जोड़ना।'::text, 9012, 1499, 1099, 799),
    ('pl_bathroom_waterproofing', 'pl_inspection', 'after_inspection', 'Bathroom waterproofing', 'बाथरूम वॉटरप्रूफ़िंग', null::text, null::text, 'Chemical waterproofing of the floor and lower walls to stop seepage.'::text, 'फ़र्श और नीचे की दीवारों पर केमिकल वॉटरप्रूफ़िंग, सीलन बंद।'::text, 9013, 1999, 1499, 999),
    ('pl_audit', 'pl_inspection', 'after_inspection', 'Full home plumbing audit', 'पूरे घर का प्लंबिंग ऑडिट', null::text, null::text, 'Safety inspection with a digital report, before purchase or after renovation.'::text, 'सुरक्षा जांच और डिजिटल रिपोर्ट, खरीद से पहले या रेनोवेशन के बाद।'::text, 9014, 499, 379, 279),
    ('pl_multi_leak', 'pl_inspection', 'after_inspection', 'Multiple leak diagnosis', 'कई लीक की जांच', null::text, null::text, 'Finds every leak source when you are not sure where it comes from.'::text, 'जब पता न हो पानी कहां से आ रहा है, सारे लीक ढूंढना।'::text, 9015, 299, 229, 169),
    ('cp_door_not_closing', 'cp_door_window', 'quick_fix', 'Door not closing properly', 'दरवाज़ा ठीक से बंद नहीं होता', null::text, null::text, null::text, null::text, 1001, 149, 119, 89),
    ('cp_door_squeak', 'cp_door_window', 'quick_fix', 'Door making noise / squeaking', 'दरवाज़े से आवाज़ आ रही', null::text, null::text, null::text, null::text, 1002, 119, 89, 69),
    ('cp_lock_repair', 'cp_door_window', 'quick_fix', 'Door lock not working', 'दरवाज़े का ताला खराब', null::text, null::text, null::text, null::text, 1003, 119, 89, 69),
    ('cp_lock_install', 'cp_door_window', 'quick_fix', 'Door lock installation', 'दरवाज़े का ताला लगाना', null::text, null::text, null::text, null::text, 1004, 119, 89, 69),
    ('cp_door_install', 'cp_door_window', 'quick_fix', 'Door installation', 'दरवाज़ा लगाना', null::text, null::text, null::text, null::text, 1005, 349, 249, 179),
    ('cp_mosquito_net', 'cp_door_window', 'quick_fix', 'Mosquito net installation', 'मच्छरदानी जाली लगाना', null::text, null::text, null::text, null::text, 1006, 119, 89, 69),
    ('cp_window_repair', 'cp_door_window', 'quick_fix', 'Window not opening / closing', 'खिड़की खुल / बंद नहीं होती', null::text, null::text, null::text, null::text, 1007, 129, 99, 79),
    ('cp_curtain_rod', 'cp_door_window', 'quick_fix', 'Curtain rod installation', 'पर्दे की रॉड लगाना', null::text, null::text, null::text, null::text, 1008, 119, 89, 69),
    ('cp_bed_repair', 'cp_furniture_wall', 'quick_fix', 'Bed broken / not stable', 'बेड टूटा / हिलता है', null::text, null::text, null::text, null::text, 2001, 199, 149, 109),
    ('cp_chair_repair', 'cp_furniture_wall', 'quick_fix', 'Chair repair', 'कुर्सी रिपेयर', null::text, null::text, null::text, null::text, 2002, 89, 69, 49),
    ('cp_table_repair', 'cp_furniture_wall', 'quick_fix', 'Table repair', 'टेबल रिपेयर', null::text, null::text, null::text, null::text, 2003, 49, 39, 29),
    ('cp_sofa_frame', 'cp_furniture_wall', 'quick_fix', 'Sofa frame repair', 'सोफ़ा फ़्रेम रिपेयर', null::text, null::text, null::text, null::text, 2004, 249, 189, 139),
    ('cp_cupboard_fix', 'cp_furniture_wall', 'quick_fix', 'Cupboard / cabinet not closing', 'अलमारी / कैबिनेट बंद नहीं होती', null::text, null::text, null::text, null::text, 2005, 79, 59, 49),
    ('cp_drawer_fix', 'cp_furniture_wall', 'quick_fix', 'Drawer not working', 'दराज़ खराब', null::text, null::text, null::text, null::text, 2006, 79, 59, 49),
    ('cp_tv_mount', 'cp_furniture_wall', 'quick_fix', 'TV wall mount fitting', 'TV दीवार पर फ़िट करना', null::text, null::text, null::text, null::text, 2007, 249, 179, 129),
    ('cp_mirror', 'cp_furniture_wall', 'quick_fix', 'Mirror installation', 'आईना लगाना', null::text, null::text, null::text, null::text, 2008, 99, 79, 59),
    ('cp_shelf', 'cp_furniture_wall', 'quick_fix', 'Shelf installation', 'शेल्फ़ लगाना', null::text, null::text, null::text, null::text, 2009, 89, 69, 49),
    ('cp_wall_hooks', 'cp_furniture_wall', 'quick_fix', 'Wall hooks / hangers', 'दीवार के हुक / हैंगर', null::text, null::text, null::text, null::text, 2010, 79, 59, 39),
    ('cp_photo_frame', 'cp_furniture_wall', 'quick_fix', 'Picture / photo frame hanging', 'तस्वीर / फ़ोटो फ़्रेम टांगना', null::text, null::text, null::text, null::text, 2011, 79, 59, 39),
    ('cp_wall_cabinet', 'cp_furniture_wall', 'quick_fix', 'Wall cabinet installation', 'दीवार की कैबिनेट लगाना', null::text, null::text, null::text, null::text, 2012, 169, 129, 99),
    ('cp_wall_drilling', 'cp_furniture_wall', 'quick_fix', 'Wall drilling', 'दीवार में छेद', 'per hole'::text, 'प्रति छेद'::text, null::text, null::text, 2013, 39, 29, 19),
    ('cp_ceiling_hanger', 'cp_furniture_wall', 'quick_fix', 'Ceiling clothes hanger', 'छत का कपड़े सुखाने का स्टैंड', null::text, null::text, null::text, null::text, 2014, 349, 249, 179),
    ('cp_wall_hanger', 'cp_furniture_wall', 'quick_fix', 'Wall clothes hanger', 'दीवार का कपड़े सुखाने का स्टैंड', null::text, null::text, null::text, null::text, 2015, 99, 79, 59),
    ('cp_mandir_fitting', 'cp_furniture_wall', 'quick_fix', 'Mandir / pooja unit fitting', 'मंदिर / पूजा यूनिट लगाना', null::text, null::text, null::text, null::text, 2016, 169, 129, 99),
    ('cp_inspection_visit', 'cp_inspection', 'diagnose_and_fix', 'Carpenter inspection visit', 'कारपेंटर जांच विज़िट', null::text, null::text, 'Expert visits, finds the problem and shows a fixed price in the app. Rs 99 is waived if you book the work.'::text, 'एक्सपर्ट आकर समस्या देखेगा और ऐप में तय कीमत दिखाएगा। काम बुक करने पर ₹99 माफ़।'::text, 9001, 99, 99, 99),
    ('cp_cupboard_lock', 'cp_inspection', 'after_inspection', 'Cupboard lock and latch repair', 'अलमारी का ताला और कुंडी रिपेयर', null::text, null::text, 'Fixes or replaces a cupboard lock, hinge or latch.'::text, 'अलमारी का ताला, कब्ज़ा या कुंडी ठीक करना या बदलना।'::text, 9002, 199, 149, 109),
    ('cp_door_closer', 'cp_inspection', 'after_inspection', 'Door closer installation', 'डोर क्लोज़र लगाना', null::text, null::text, 'Hydraulic auto-close mechanism fitted on the door frame.'::text, 'दरवाज़े पर हाइड्रॉलिक अपने-आप बंद होने वाला क्लोज़र।'::text, 9003, 299, 229, 169),
    ('cp_door_frame', 'cp_inspection', 'after_inspection', 'Door frame repair / replacement', 'दरवाज़े की चौखट रिपेयर / बदलना', null::text, null::text, 'Repairs or replaces a damaged or termite-eaten door frame.'::text, 'खराब या दीमक लगी चौखट ठीक करना या बदलना।'::text, 9004, 599, 449, 329),
    ('cp_sliding_door', 'cp_inspection', 'after_inspection', 'Sliding door mechanism fitting', 'स्लाइडिंग दरवाज़े का मैकेनिज़्म', null::text, null::text, 'Track and roller system for a wardrobe or room divider.'::text, 'अलमारी या पार्टीशन के लिए ट्रैक और रोलर सिस्टम।'::text, 9005, 799, 599, 449),
    ('cp_security_door', 'cp_inspection', 'after_inspection', 'Security / heavy door installation', 'सिक्योरिटी / भारी दरवाज़ा लगाना', null::text, null::text, 'Heavy-duty door and frame with a multi-point lock.'::text, 'मल्टी-पॉइंट ताले वाला मज़बूत दरवाज़ा और चौखट।'::text, 9006, 1499, 1099, 799),
    ('cp_window_grille', 'cp_inspection', 'after_inspection', 'Window grille installation', 'खिड़की की ग्रिल लगाना', null::text, null::text, 'Metal grille fitted on the window frame for security.'::text, 'सुरक्षा के लिए खिड़की पर लोहे की ग्रिल।'::text, 9007, 699, 529, 389),
    ('cp_modular_kitchen', 'cp_inspection', 'after_inspection', 'Modular kitchen installation', 'मॉड्यूलर किचन लगाना', null::text, null::text, 'Full modular kitchen cabinet fitting, quoted per unit.'::text, 'मॉड्यूलर किचन कैबिनेट की पूरी फ़िटिंग, प्रति यूनिट।'::text, 9008, 2999, 2299, 1699),
    ('cp_modular_wardrobe', 'cp_inspection', 'after_inspection', 'Modular wardrobe installation', 'मॉड्यूलर वॉर्डरोब लगाना', null::text, null::text, 'Built-in wardrobe system with internal fittings.'::text, 'अंदर की फ़िटिंग समेत बिल्ट-इन वॉर्डरोब।'::text, 9009, 2499, 1899, 1399),
    ('cp_false_ceiling', 'cp_inspection', 'after_inspection', 'False ceiling (one room)', 'फ़ॉल्स सीलिंग (एक कमरा)', null::text, null::text, 'Gypsum or POP false ceiling: frame, board and finish.'::text, 'जिप्सम या POP फ़ॉल्स सीलिंग: फ़्रेम, बोर्ड और फ़िनिश।'::text, 9010, 3999, 2999, 2199),
    ('cp_wooden_flooring', 'cp_inspection', 'after_inspection', 'Wooden flooring (per room)', 'लकड़ी का फ़र्श (प्रति कमरा)', null::text, null::text, 'Laminate or hardwood laying with base preparation.'::text, 'बेस तैयार करके लैमिनेट या हार्डवुड बिछाना।'::text, 9011, 2499, 1899, 1399),
    ('cp_custom_furniture', 'cp_inspection', 'after_inspection', 'Custom furniture making', 'अपनी पसंद का फ़र्नीचर बनवाना', null::text, null::text, 'The carpenter builds to your design at home, quoted per piece.'::text, 'कारपेंटर घर पर आपकी पसंद से बनाएगा, प्रति पीस।'::text, 9012, 1999, 1499, 999),
    ('cp_sofa_reupholstery', 'cp_inspection', 'after_inspection', 'Complete sofa reupholstery', 'सोफ़े का पूरा नया कवर और फ़ोम', null::text, null::text, 'Full fabric and foam replacement for a sofa.'::text, 'सोफ़े का पूरा कपड़ा और फ़ोम बदलना।'::text, 9013, 1499, 1099, 799),
    ('cp_antique_restore', 'cp_inspection', 'after_inspection', 'Antique furniture restoration', 'पुराने फ़र्नीचर की मरम्मत', null::text, null::text, 'Polish, veneer and joint repair for old furniture.'::text, 'पुराने फ़र्नीचर की पॉलिश, विनियर और जोड़ों की मरम्मत।'::text, 9014, 999, 749, 549),
    ('cp_anti_termite', 'cp_inspection', 'after_inspection', 'Anti-termite wood treatment', 'दीमक रोधी लकड़ी का ट्रीटमेंट', null::text, null::text, 'Chemical treatment of all wood in the home.'::text, 'घर की सारी लकड़ी का केमिकल ट्रीटमेंट।'::text, 9015, 1999, 1499, 999),
    ('cp_woodwork_audit', 'cp_inspection', 'after_inspection', 'Full home woodwork audit', 'पूरे घर की लकड़ी के काम की जांच', null::text, null::text, 'Assessment of all wood items with a digital report.'::text, 'सभी लकड़ी के सामान की जांच और डिजिटल रिपोर्ट।'::text, 9016, 499, 379, 279),
    ('fa_single_bed', 'fa_bed_wardrobe', 'quick_fix', 'Single bed assembly', 'सिंगल बेड जोड़ना', null::text, null::text, null::text, null::text, 1001, 349, 249, 179),
    ('fa_double_bed', 'fa_bed_wardrobe', 'quick_fix', 'Double bed assembly', 'डबल बेड जोड़ना', null::text, null::text, null::text, null::text, 1002, 449, 299, 199),
    ('fa_bunk_bed', 'fa_bed_wardrobe', 'quick_fix', 'Bunk / loft bed assembly', 'बंक / लॉफ़्ट बेड जोड़ना', null::text, null::text, null::text, null::text, 1003, 699, 499, 349),
    ('fa_kids_bed', 'fa_bed_wardrobe', 'quick_fix', 'Children''s bed assembly', 'बच्चों का बेड जोड़ना', null::text, null::text, null::text, null::text, 1004, 349, 249, 179),
    ('fa_diwan', 'fa_bed_wardrobe', 'quick_fix', 'Diwan / day bed assembly', 'दीवान / डे बेड जोड़ना', null::text, null::text, null::text, null::text, 1005, 399, 279, 199),
    ('fa_wardrobe_1', 'fa_bed_wardrobe', 'quick_fix', 'Wardrobe assembly (1 door)', 'अलमारी जोड़ना (1 दरवाज़ा)', null::text, null::text, null::text, null::text, 1006, 449, 299, 219),
    ('fa_wardrobe_2', 'fa_bed_wardrobe', 'quick_fix', 'Wardrobe assembly (2 doors)', 'अलमारी जोड़ना (2 दरवाज़े)', null::text, null::text, null::text, null::text, 1007, 599, 449, 299),
    ('fa_wardrobe_3', 'fa_bed_wardrobe', 'quick_fix', 'Wardrobe assembly (3 doors)', 'अलमारी जोड़ना (3 दरवाज़े)', null::text, null::text, null::text, null::text, 1008, 699, 499, 349),
    ('fa_wardrobe_4', 'fa_bed_wardrobe', 'quick_fix', 'Wardrobe assembly (4 doors)', 'अलमारी जोड़ना (4 दरवाज़े)', null::text, null::text, null::text, null::text, 1009, 799, 599, 399),
    ('fa_sofa', 'fa_sofa_table', 'quick_fix', 'Sofa assembly', 'सोफ़ा जोड़ना', null::text, null::text, null::text, null::text, 2001, 349, 249, 179),
    ('fa_l_sofa', 'fa_sofa_table', 'quick_fix', 'L-shaped sofa assembly', 'L-आकार का सोफ़ा जोड़ना', null::text, null::text, null::text, null::text, 2002, 449, 349, 249),
    ('fa_sofa_cum_bed', 'fa_sofa_table', 'quick_fix', 'Sofa cum bed assembly', 'सोफ़ा कम बेड जोड़ना', null::text, null::text, null::text, null::text, 2003, 399, 299, 199),
    ('fa_recliner', 'fa_sofa_table', 'quick_fix', 'Recliner assembly', 'रिक्लाइनर जोड़ना', null::text, null::text, null::text, null::text, 2004, 299, 219, 159),
    ('fa_chair', 'fa_sofa_table', 'quick_fix', 'Chair assembly', 'कुर्सी जोड़ना', null::text, null::text, null::text, null::text, 2005, 199, 149, 99),
    ('fa_office_chair', 'fa_sofa_table', 'quick_fix', 'Office chair assembly', 'ऑफ़िस कुर्सी जोड़ना', null::text, null::text, null::text, null::text, 2006, 199, 149, 99),
    ('fa_dining_table', 'fa_sofa_table', 'quick_fix', 'Dining table assembly', 'डाइनिंग टेबल जोड़ना', null::text, null::text, null::text, null::text, 2007, 249, 179, 129),
    ('fa_dining_set', 'fa_sofa_table', 'quick_fix', 'Dining table with chairs', 'कुर्सियों समेत डाइनिंग टेबल', null::text, null::text, null::text, null::text, 2008, 499, 349, 249),
    ('fa_study_table', 'fa_sofa_table', 'quick_fix', 'Study / work table assembly', 'स्टडी / वर्क टेबल जोड़ना', null::text, null::text, null::text, null::text, 2009, 299, 219, 159),
    ('fa_coffee_table', 'fa_sofa_table', 'quick_fix', 'Coffee / side table assembly', 'कॉफ़ी / साइड टेबल जोड़ना', null::text, null::text, null::text, null::text, 2010, 199, 149, 99),
    ('fa_tv_unit', 'fa_sofa_table', 'quick_fix', 'TV unit assembly', 'TV यूनिट जोड़ना', null::text, null::text, null::text, null::text, 2011, 499, 349, 249),
    ('fa_tv_bench', 'fa_sofa_table', 'quick_fix', 'TV bench assembly', 'TV बेंच जोड़ना', null::text, null::text, null::text, null::text, 2012, 349, 249, 179),
    ('fa_bookshelf', 'fa_storage_special', 'quick_fix', 'Bookshelf assembly', 'बुकशेल्फ़ जोड़ना', null::text, null::text, null::text, null::text, 3001, 199, 149, 99),
    ('fa_shoe_rack', 'fa_storage_special', 'quick_fix', 'Shoe rack assembly', 'जूतों का रैक जोड़ना', null::text, null::text, null::text, null::text, 3002, 149, 119, 89),
    ('fa_shoe_cabinet', 'fa_storage_special', 'quick_fix', 'Shoe cabinet assembly', 'जूतों की कैबिनेट जोड़ना', null::text, null::text, null::text, null::text, 3003, 249, 179, 129),
    ('fa_cabinet', 'fa_storage_special', 'quick_fix', 'Cabinet assembly', 'कैबिनेट जोड़ना', null::text, null::text, null::text, null::text, 3004, 349, 249, 179),
    ('fa_utensil_rack', 'fa_storage_special', 'quick_fix', 'Utensil rack assembly', 'बर्तन रैक जोड़ना', null::text, null::text, null::text, null::text, 3005, 199, 149, 99),
    ('fa_dressing_table', 'fa_storage_special', 'quick_fix', 'Dressing table assembly', 'ड्रेसिंग टेबल जोड़ना', null::text, null::text, null::text, null::text, 3006, 349, 249, 179),
    ('fa_kids_desk', 'fa_storage_special', 'quick_fix', 'Children''s study desk and chair', 'बच्चों की स्टडी डेस्क और कुर्सी', null::text, null::text, null::text, null::text, 3007, 549, 399, 279),
    ('fa_baby_cot', 'fa_storage_special', 'quick_fix', 'Baby cot assembly', 'बेबी कॉट जोड़ना', null::text, null::text, null::text, null::text, 3008, 299, 219, 159),
    ('fa_mandir', 'fa_storage_special', 'quick_fix', 'Mandir / pooja unit assembly', 'मंदिर / पूजा यूनिट जोड़ना', null::text, null::text, null::text, null::text, 3009, 169, 129, 99),
    ('fa_pooja_shelf', 'fa_storage_special', 'quick_fix', 'Pooja shelf assembly', 'पूजा शेल्फ़ जोड़ना', null::text, null::text, null::text, null::text, 3010, 219, 159, 119),
    ('fa_outdoor_set', 'fa_storage_special', 'quick_fix', 'Outdoor table and chairs', 'बाहर की टेबल और कुर्सियां', null::text, null::text, null::text, null::text, 3011, 199, 149, 99),
    ('fa_inspection_visit', 'fa_inspection', 'diagnose_and_fix', 'Furniture expert inspection visit', 'फ़र्नीचर एक्सपर्ट जांच विज़िट', null::text, null::text, 'Expert visits, finds the problem and shows a fixed price in the app. Rs 99 is waived if you book the work.'::text, 'एक्सपर्ट आकर समस्या देखेगा और ऐप में तय कीमत दिखाएगा। काम बुक करने पर ₹99 माफ़।'::text, 9001, 99, 99, 99),
    ('fa_hydraulic_bed', 'fa_inspection', 'after_inspection', 'Hydraulic bed assembly', 'हाइड्रॉलिक बेड जोड़ना', null::text, null::text, 'Lift-up storage bed with complex spring and hinge fitting.'::text, 'ऊपर उठने वाला स्टोरेज बेड, स्प्रिंग और कब्ज़ों की फ़िटिंग।'::text, 9002, 1299, 999, 699),
    ('fa_murphy_bed', 'fa_inspection', 'after_inspection', 'Murphy / wall bed installation', 'मर्फ़ी / दीवार बेड लगाना', null::text, null::text, 'Fold-into-wall bed with wall bracket anchoring and mechanism setup.'::text, 'दीवार में मुड़ने वाला बेड, ब्रैकेट और मैकेनिज़्म सेटअप।'::text, 9003, 1999, 1499, 999),
    ('fa_gym_equipment', 'fa_inspection', 'after_inspection', 'Gym equipment assembly', 'जिम का सामान जोड़ना', null::text, null::text, 'Treadmill, multi-gym or exercise bike, quoted per piece.'::text, 'ट्रेडमिल, मल्टी-जिम या एक्सरसाइज़ बाइक, प्रति पीस।'::text, 9004, 999, 749, 549),
    ('fa_modular_sofa', 'fa_inspection', 'after_inspection', 'Modular sofa system', 'मॉड्यूलर सोफ़ा सिस्टम', null::text, null::text, 'Multi-section sofa with a clip-connect mechanism.'::text, 'क्लिप से जुड़ने वाला कई हिस्सों का सोफ़ा।'::text, 9005, 699, 529, 389),
    ('fa_home_office', 'fa_inspection', 'after_inspection', 'Complete home office setup', 'पूरा होम ऑफ़िस सेटअप', null::text, null::text, 'Desk, storage, shelving and cable management assembled together.'::text, 'डेस्क, स्टोरेज, शेल्फ़ और केबल मैनेजमेंट एक साथ।'::text, 9006, 1499, 1099, 799),
    ('fa_swing', 'fa_inspection', 'after_inspection', 'Outdoor swing / hammock install', 'झूला / हैमॉक लगाना', null::text, null::text, 'Ceiling or frame mounted; needs structural fixing.'::text, 'छत या फ़्रेम पर लगाना, मज़बूत फ़िक्सिंग ज़रूरी।'::text, 9007, 799, 599, 449),
    ('fa_recliner_repair', 'fa_inspection', 'after_inspection', 'Recliner mechanism repair', 'रिक्लाइनर मैकेनिज़्म रिपेयर', null::text, null::text, 'Stuck or broken recliner mechanism repaired at home.'::text, 'अटका या टूटा रिक्लाइनर मैकेनिज़्म घर पर ठीक।'::text, 9008, 499, 379, 279),
    ('fa_sofa_bed_repair', 'fa_inspection', 'after_inspection', 'Sofa bed mechanism repair', 'सोफ़ा बेड मैकेनिज़्म रिपेयर', null::text, null::text, 'Stuck or broken fold-out bed diagnosed and repaired at home.'::text, 'अटका या टूटा फ़ोल्ड-आउट बेड घर पर ठीक।'::text, 9009, 499, 379, 279),
    ('fa_glass_furniture', 'fa_inspection', 'after_inspection', 'Glass furniture assembly', 'कांच का फ़र्नीचर जोड़ना', null::text, null::text, 'Tempered glass table or cabinet, handled and fitted with care.'::text, 'टेम्पर्ड कांच की टेबल या कैबिनेट, ध्यान से फ़िटिंग।'::text, 9010, 699, 529, 389),
    ('fa_office_bulk', 'fa_inspection', 'after_inspection', 'Conference / office bulk setup', 'कॉन्फ़्रेंस / ऑफ़िस बल्क सेटअप', null::text, null::text, 'Several workstations or a large meeting table, quoted per unit.'::text, 'कई वर्कस्टेशन या बड़ी मीटिंग टेबल, प्रति यूनिट।'::text, 9011, 1999, 1499, 999),
    ('fa_sliding_wardrobe', 'fa_inspection', 'after_inspection', 'Sliding wardrobe door repair', 'स्लाइडिंग अलमारी दरवाज़ा रिपेयर', null::text, null::text, 'Track, roller or alignment repair for sliding doors.'::text, 'स्लाइडिंग दरवाज़े का ट्रैक, रोलर या अलाइनमेंट ठीक करना।'::text, 9012, 399, 299, 219),
    ('fa_polish', 'fa_inspection', 'after_inspection', 'Full furniture polish (per piece)', 'फ़र्नीचर की पूरी पॉलिश (प्रति पीस)', null::text, null::text, 'Spray or wipe polish restoration for wooden furniture.'::text, 'लकड़ी के फ़र्नीचर की स्प्रे या हाथ से पॉलिश।'::text, 9013, 599, 449, 329)
),
inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, unit_en, unit_hi, description_en, description_hi, sort_order)
  select s.code, c.trade, s.job_type::public.job_type, c.id, s.name_en, s.name_hi, s.unit_en, s.unit_hi, s.description_en, s.description_hi, s.sort_order
    from s
    join public.service_categories c on c.code = s.category
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i
  join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;
