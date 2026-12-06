-- Launch catalogue: the first service zone, every bookable service and its price per city tier.
-- This is a migration (not seed data) so hosted projects get it through `supabase db push`;
-- without an active zone and a rate card no booking can be priced.
-- Prices come from the master plan, section 8.1 (Quick Fix, labour only) and 8.2 (diagnosis visits).
-- Tier 1 = Metro column, tier 2 = Tier-2 column. Tier 3 uses tier-2 prices until decided.
-- Safe to run more than once: existing rows are left as they are, so prices changed later
-- (in the dashboard or the admin app) are never overwritten.

insert into public.zones (code, name, city, city_tier, is_active)
values ('pilot-1', 'Pilot zone', 'Pilot city', 2, true)
on conflict (code) do nothing;

with s (code, trade, job_type, name_en, name_hi, unit_en, unit_hi, sort_order, metro, tier2) as (
  values
    -- Plumbing
    ('tap_repair',            'plumbing', 'quick_fix', 'Tap repair / replace',          'नल रिपेयर / बदलना',           null, null, 10, 149, 99),
    ('basin_blockage',        'plumbing', 'quick_fix', 'Basin / sink blockage',         'बेसिन / सिंक जाम',             null, null, 20, 249, 199),
    ('toilet_blockage',       'plumbing', 'quick_fix', 'Toilet blockage',               'टॉयलेट जाम',                   null, null, 30, 399, 299),
    ('flush_tank_repair',     'plumbing', 'quick_fix', 'Flush tank repair',             'फ्लश टैंक रिपेयर',             null, null, 40, 249, 199),
    ('jet_spray_install',     'plumbing', 'quick_fix', 'Jet spray / shower install',    'जेट स्प्रे / शावर लगाना',       null, null, 50, 179, 129),
    ('geyser_install',        'plumbing', 'quick_fix', 'Geyser install',                'गीज़र लगाना',                  null, null, 60, 499, 399),
    ('geyser_repair',         'plumbing', 'quick_fix', 'Geyser repair',                 'गीज़र रिपेयर',                  null, null, 70, 299, 249),
    ('drain_blockage',        'plumbing', 'quick_fix', 'Bathroom / kitchen drain block','बाथरूम / किचन नाली जाम',       null, null, 80, 299, 249),
    ('water_pump_repair',     'plumbing', 'quick_fix', 'Water pump repair',             'पानी की मोटर रिपेयर',          null, null, 90, 449, 349),
    ('tank_cleaning_1000l',   'plumbing', 'quick_fix', 'Water tank cleaning (1000 L)',  'पानी की टंकी सफ़ाई (1000 ली.)', null, null, 100, 599, 449),
    ('pipe_joint_leak',       'plumbing', 'quick_fix', 'Pipe joint leak (exposed)',     'पाइप जोड़ से लीकेज (खुला)',     null, null, 110, 199, 149),
    ('waste_pipe_leak',       'plumbing', 'quick_fix', 'Waste pipe leak under sink',    'सिंक के नीचे वेस्ट पाइप लीकेज', null, null, 120, 199, 149),
    -- Electrical
    ('ceiling_fan_repair',    'electrical', 'quick_fix', 'Ceiling fan repair',          'छत का पंखा रिपेयर',            null, null, 10, 199, 149),
    ('fan_install',           'electrical', 'quick_fix', 'Fan install / uninstall',     'पंखा लगाना / उतारना',          null, null, 20, 249, 179),
    ('switch_socket_replace', 'electrical', 'quick_fix', 'Switch / socket replace',     'स्विच / सॉकेट बदलना',          null, null, 30, 99, 79),
    ('switchboard_repair',    'electrical', 'quick_fix', 'Switchboard repair',          'स्विचबोर्ड रिपेयर',             null, null, 40, 199, 149),
    ('mcb_fuse_problem',      'electrical', 'quick_fix', 'MCB / fuse problem',          'MCB / फ्यूज़ की समस्या',        null, null, 50, 199, 149),
    ('light_install',         'electrical', 'quick_fix', 'Light / tubelight install',   'लाइट / ट्यूबलाइट लगाना',        null, null, 60, 129, 99),
    ('room_no_power',         'electrical', 'quick_fix', 'Room has no power (find & fix)','कमरे में बिजली नहीं (ढूंढकर ठीक करना)', null, null, 70, 249, 199),
    ('tv_wall_mount',         'electrical', 'quick_fix', 'TV wall mount',               'TV दीवार पर लगाना',            null, null, 80, 449, 349),
    ('inverter_install',      'electrical', 'quick_fix', 'Inverter install',            'इन्वर्टर लगाना',                null, null, 90, 449, 349),
    ('doorbell',              'electrical', 'quick_fix', 'Doorbell install / repair',   'डोरबेल लगाना / रिपेयर',         null, null, 100, 129, 99),
    -- Carpentry
    ('door_lock_install',     'carpentry', 'quick_fix', 'Door lock install',            'दरवाज़े का ताला लगाना',          null, null, 10, 249, 199),
    ('door_alignment',        'carpentry', 'quick_fix', 'Door alignment / squeak',      'दरवाज़ा ठीक बैठाना / आवाज़',      null, null, 20, 199, 149),
    ('curtain_rod',           'carpentry', 'quick_fix', 'Curtain rod',                  'पर्दे की रॉड',                  'per set', 'प्रति सेट', 30, 149, 129),
    ('shelf_install',         'carpentry', 'quick_fix', 'Shelf install',                'शेल्फ़ लगाना',                  null, null, 40, 199, 149),
    ('bed_assembly_double',   'carpentry', 'quick_fix', 'Double bed assembly',          'डबल बेड जोड़ना',                null, null, 50, 499, 399),
    ('wall_drilling',         'carpentry', 'quick_fix', 'Wall drilling',                'दीवार में छेद',                 'per hole', 'प्रति छेद', 60, 59, 49),
    -- Small leak fixes (waterproofing)
    ('grout_refill',          'waterproofing', 'quick_fix', 'Grout re-fill',            'टाइल के जोड़ भरना',             'up to 10 sq.ft', '10 वर्ग फुट तक', 10, 399, 299),
    ('silicone_reseal',       'waterproofing', 'quick_fix', 'Silicone re-seal (basin / tub)', 'सिलिकॉन सील (बेसिन / टब)', null, null, 20, 249, 199),
    -- Diagnosis visits (plan 8.2). Fee is adjusted against the work if booked within 15 days.
    ('leak_detective_visit',  'waterproofing', 'diagnose_and_fix', 'Leak Detective visit', 'लीक डिटेक्टिव विज़िट',        null, null, 100, 399, 299),
    ('electrical_health_check','electrical', 'diagnose_and_fix', 'Electrical Health Check', 'बिजली हेल्थ चेक',            null, null, 200, 349, 249),
    ('plumbing_diagnosis',    'plumbing', 'diagnose_and_fix', 'Plumbing / pressure diagnosis', 'प्लंबिंग / प्रेशर जांच',     null, null, 200, 349, 249)
),
inserted_services as (
  insert into public.services (code, trade, job_type, name_en, name_hi, unit_en, unit_hi, sort_order)
  select code, trade::public.trade, job_type::public.job_type, name_en, name_hi, unit_en, unit_hi, sort_order from s
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case when t.tier = 1 then s.metro else s.tier2 end) * 100
  from inserted_services i
  join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;
