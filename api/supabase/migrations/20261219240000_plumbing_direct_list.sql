-- Plumbing direct booking: one name per job, no slash or "and" in a direct name, nothing that needs more than about
-- 2 hours, and the two jobs that need a workshop moved to appliances.
--
--   * Merged into "Tap repair": tap leaking or dripping, tap not working.
--   * Merged into "Shower repair": shower not working, shower leaking.
--   * Merged into "Drain blocked": drain cleaning.
--   * "Toilet blocked / not flushing" becomes "Toilet blocked" (Flush not working already covers the flush).
--   * Renamed: Sink blocked, Sink installation, Toilet leakage, Jet spray repair, RO connection.
--   * New direct jobs: Angle valve replacement, Float valve replacement.
--   * Geyser repair is an appliance (it already exists as an appliance type); the plumbing one is switched off.
--   * Water pump repair is an appliance: new type "Water pump" with "Water pump repair" quoted after inspection.
-- Services that are merged away are switched off, not deleted, so old bookings keep their lines.
-- The prices of the new services are a first guess and are set again when the price list is reviewed.

-- ---------------------------------------------------------------- merged away or moved to appliances
update public.services set is_active = false
 where code in ('pl_tap_not_working', 'pl_shower_leak', 'pl_drain_cleaning', 'pl_geyser_repair', 'pl_pump_repair');

-- ---------------------------------------------------------------- renamed (the code, photo and price stay)
update public.services set name_en = 'Tap repair', name_hi = 'नल रिपेयर' where code = 'pl_tap_leak';
update public.services set name_en = 'Toilet blocked', name_hi = 'टॉयलेट जाम' where code = 'pl_toilet_blocked';
update public.services set name_en = 'Toilet leakage', name_hi = 'टॉयलेट लीकेज' where code = 'pl_toilet_leak';
update public.services set name_en = 'Jet spray repair', name_hi = 'जेट स्प्रे रिपेयर' where code = 'pl_jet_spray_repair';
update public.services set name_en = 'Shower repair', name_hi = 'शावर रिपेयर' where code = 'pl_shower_repair';
update public.services set name_en = 'Sink blocked', name_hi = 'सिंक जाम' where code = 'pl_kitchen_sink_blocked';
update public.services set name_en = 'Sink installation', name_hi = 'सिंक लगाना' where code = 'pl_kitchen_sink_install';
update public.services set name_en = 'RO connection', name_hi = 'RO कनेक्शन' where code = 'pl_ro_connection';

-- ---------------------------------------------------------------- new direct jobs
with s (code, category, name_en, name_hi, sort_order, t1, t2, t3) as (
  values
    ('pl_angle_valve', 'pl_tap_basin', 'Angle valve replacement', 'एंगल वाल्व बदलना', 1009, 89, 69, 49),
    ('pl_float_valve', 'pl_drain_pump', 'Float valve replacement', 'फ़्लोट वाल्व बदलना', 3010, 149, 119, 89)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order)
  select s.code, 'plumbing', 'quick_fix'::public.job_type, c.id, s.name_en, s.name_hi, s.sort_order
    from s join public.service_categories c on c.code = s.category
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------- Water pump repair (appliance)
insert into public.appliance_types (code, name_en, name_hi, sort_order)
values ('water_pump', 'Water pump', 'वाटर पंप', 110)
on conflict (code) do nothing;

with s (code, name_en, name_hi, sort_order, t1, t2, t3) as (
  values ('ap_water_pump_repair', 'Water pump repair', 'वाटर पंप रिपेयर', 9110, 449, 349, 249)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order)
  select s.code, c.trade, 'after_inspection'::public.job_type, c.id, s.name_en, s.name_hi, s.sort_order
    from s join public.service_categories c on c.code = 'ap_repair'
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;
