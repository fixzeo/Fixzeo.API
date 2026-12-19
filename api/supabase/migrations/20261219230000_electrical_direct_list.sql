-- Electrical direct booking: one name per job, nothing that cannot be fixed in about 2 hours, and Stabiliser repair
-- as an appliance (it goes to a workshop).
--
--   * Merged into "Fan repair": ceiling fan not working, fan slow or noisy, table or wall fan repair.
--   * "Fan regulator replacement" stays as its own direct job.
--   * Merged into "Light fixture installation": light fitting and ceiling light.
--   * Tubelight repair and install becomes "Tubelight replacement", next to "Bulb replacement".
--   * "Fancy light installation" is split from the chandelier.
--   * New direct jobs: switch repair, socket repair, MCB replacement, fuse replacement.
--   * CCTV installation moves to after inspection (the number of cameras and the cabling vary).
--   * Socket or switchboard repair after inspection is dropped: switch repair and socket repair replace it.
--   * New appliance type Stabiliser with "Stabiliser repair" (quoted after the expert has looked at it).
-- Services that are merged away are switched off, not deleted, so old bookings keep their lines.
-- The prices of the new services are a first guess and are set again when the price list is reviewed.

-- ---------------------------------------------------------------- merged away
update public.services set is_active = false
 where code in ('el_fan_slow_noise', 'el_table_fan_repair', 'el_ceiling_light', 'el_socket_board_repair');

-- ---------------------------------------------------------------- renamed (the code, photo and price stay)
update public.services set name_en = 'Fan repair', name_hi = 'पंखा रिपेयर', sort_order = 1002 where code = 'el_ceiling_fan_dead';
update public.services set name_en = 'Fan regulator replacement', name_hi = 'फ़ैन रेगुलेटर बदलना', sort_order = 1003 where code = 'el_fan_regulator';
update public.services set name_en = 'Exhaust fan repair', name_hi = 'एग्ज़ॉस्ट फ़ैन रिपेयर' where code = 'el_exhaust_fan_repair';
update public.services set name_en = 'Light fixture installation', name_hi = 'लाइट फ़िक्सचर लगाना', sort_order = 2003 where code = 'el_light_fitting';
update public.services set name_en = 'Bulb replacement', sort_order = 2002 where code = 'el_bulb_replace';
update public.services set name_en = 'Tubelight replacement', name_hi = 'ट्यूबलाइट बदलना', sort_order = 2004 where code = 'el_tubelight';
update public.services set name_en = 'Chandelier installation', name_hi = 'झूमर लगाना', sort_order = 2005 where code = 'el_chandelier';
update public.services set name_en = 'Doorbell repair', name_hi = 'डोरबेल रिपेयर' where code = 'el_doorbell_repair';
update public.services set name_en = 'Inverter repair', name_hi = 'इन्वर्टर रिपेयर', sort_order = 3005 where code = 'el_inverter_repair';

-- ---------------------------------------------------------------- new direct jobs
insert into public.service_categories (code, trade, name_en, name_hi, sort_order)
values ('el_switches', 'electrical', 'Switches and power', 'स्विच और पावर', 25)
on conflict (code) do nothing;

with s (code, category, name_en, name_hi, sort_order, t1, t2, t3) as (
  values
    ('el_fancy_light', 'el_lights', 'Fancy light installation', 'फ़ैंसी लाइट लगाना', 2006, 349, 249, 179),
    ('el_switch_repair', 'el_switches', 'Switch repair', 'स्विच रिपेयर', 1001, 99, 79, 59),
    ('el_socket_repair', 'el_switches', 'Socket repair', 'सॉकेट रिपेयर', 1002, 99, 79, 59),
    ('el_mcb_replace', 'el_switches', 'MCB replacement', 'MCB बदलना', 1003, 149, 119, 89),
    ('el_fuse_replace', 'el_switches', 'Fuse replacement', 'फ़्यूज़ बदलना', 1004, 99, 79, 59)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order)
  select s.code, 'electrical', 'quick_fix'::public.job_type, c.id, s.name_en, s.name_hi, s.sort_order
    from s join public.service_categories c on c.code = s.category
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------- CCTV moves to after inspection
update public.services
   set job_type = 'after_inspection',
       category_id = (select id from public.service_categories where code = 'el_inspection'),
       description_en = 'Fits cameras, the recorder and the cabling. The expert looks at the site first and quotes by the number of cameras.',
       description_hi = 'कैमरे, रिकॉर्डर और केबल लगाना। एक्सपर्ट पहले जगह देखकर कैमरों की संख्या के हिसाब से कोटेशन देता है।',
       sort_order = 9016
 where code = 'el_cctv_install';

-- ---------------------------------------------------------------- Stabiliser repair (appliance)
insert into public.appliance_types (code, name_en, name_hi, sort_order)
values ('stabiliser', 'Stabiliser', 'स्टेबलाइज़र', 100)
on conflict (code) do nothing;

with s (code, name_en, name_hi, sort_order, t1, t2, t3) as (
  values ('ap_stabiliser_repair', 'Stabiliser repair', 'स्टेबलाइज़र रिपेयर', 9100, 399, 299, 229)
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
