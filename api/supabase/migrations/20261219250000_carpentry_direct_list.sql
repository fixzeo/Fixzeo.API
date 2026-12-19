-- Carpentry direct booking: one name per job, no slash or "and" in a direct name, and the jobs that need a look first
-- are quoted after inspection.
--
--   * Moved to after inspection: door not closing, door making noise, door closer installation, door installation,
--     bed repair, chair repair, table repair, sofa frame repair, cupboard repair, drawer repair.
--   * Merged into "Wall hook installation": wall hooks or hangers, wall clothes hanger.
--   * "Cupboard lock and latch repair" is split into two direct jobs: cupboard lock repair, cupboard latch repair.
--   * TV wall mounting stays in electrical only; the carpentry one is switched off.
--   * Renamed: Door lock repair, Window repair, Picture frame hanging, Ceiling clothes hanger installation, Mandir fitting.
-- Services that are merged away are switched off, not deleted, so old bookings keep their lines.
-- The prices of the new services are a first guess and are set again when the price list is reviewed.

-- ---------------------------------------------------------------- merged away or moved to electrical
update public.services set is_active = false
 where code in ('cp_wall_hanger', 'cp_tv_mount', 'cp_cupboard_lock');

-- ---------------------------------------------------------------- renamed (the code, photo and price stay)
update public.services set name_en = 'Door lock repair', name_hi = 'दरवाज़े के ताले का रिपेयर' where code = 'cp_lock_repair';
update public.services set name_en = 'Window repair', name_hi = 'खिड़की रिपेयर' where code = 'cp_window_repair';
update public.services set name_en = 'Wall hook installation', name_hi = 'दीवार पर हुक लगाना' where code = 'cp_wall_hooks';
update public.services set name_en = 'Picture frame hanging', name_hi = 'तस्वीर का फ़्रेम टांगना' where code = 'cp_photo_frame';
update public.services set name_en = 'Ceiling clothes hanger installation', name_hi = 'छत पर कपड़े सुखाने का हैंगर लगाना' where code = 'cp_ceiling_hanger';
update public.services set name_en = 'Mandir fitting', name_hi = 'मंदिर फ़िटिंग' where code = 'cp_mandir_fitting';

-- ---------------------------------------------------------------- new direct jobs
with s (code, category, name_en, name_hi, sort_order, t1, t2, t3) as (
  values
    ('cp_cupboard_lock_repair', 'cp_furniture_wall', 'Cupboard lock repair', 'अलमारी के ताले का रिपेयर', 2017, 149, 119, 89),
    ('cp_cupboard_latch_repair', 'cp_furniture_wall', 'Cupboard latch repair', 'अलमारी की कुंडी का रिपेयर', 2018, 99, 79, 59)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order)
  select s.code, 'carpentry', 'quick_fix'::public.job_type, c.id, s.name_en, s.name_hi, s.sort_order
    from s join public.service_categories c on c.code = s.category
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------- moved to after inspection
with m (code, name_en, name_hi, description_en, description_hi, sort_order) as (
  values
    ('cp_door_not_closing', 'Door not closing', 'दरवाज़ा बंद नहीं होता',
     'Finds why the door does not close (hinges, frame, swelling) and fixes it.',
     'पता लगाता है कि दरवाज़ा क्यों बंद नहीं होता (कब्ज़े, चौखट, फूलना) और ठीक करता है।', 9021),
    ('cp_door_squeak', 'Door making noise', 'दरवाज़े से आवाज़',
     'Finds the cause of the noise in hinges or the frame and fixes it.',
     'कब्ज़ों या चौखट में आवाज़ का कारण ढूँढकर ठीक करता है।', 9022),
    ('cp_door_closer', 'Door closer installation', 'डोर क्लोज़र लगाना',
     'Fits a door closer and adjusts it for the door.',
     'डोर क्लोज़र लगाकर दरवाज़े के हिसाब से सेट करता है।', 9023),
    ('cp_door_install', 'Door installation', 'दरवाज़ा लगाना',
     'Fits a new door, including hinges and the frame fixing.',
     'नया दरवाज़ा लगाना, कब्ज़े और चौखट की फ़िटिंग सहित।', 9024),
    ('cp_bed_repair', 'Bed repair', 'बेड रिपेयर',
     'Fixes a broken or wobbly bed frame, slats or joints.',
     'टूटे या हिलते बेड का फ़्रेम, पट्टियाँ या जोड़ ठीक करता है।', 9025),
    ('cp_chair_repair', 'Chair repair', 'कुर्सी रिपेयर',
     'Repairs loose or broken legs, joints and backs of a chair.',
     'कुर्सी के ढीले या टूटे पाये, जोड़ और पीठ ठीक करता है।', 9026),
    ('cp_table_repair', 'Table repair', 'टेबल रिपेयर',
     'Repairs loose legs, joints and tops of a table.',
     'टेबल के ढीले पाये, जोड़ और ऊपरी हिस्से को ठीक करता है।', 9027),
    ('cp_sofa_frame', 'Sofa frame repair', 'सोफ़ा फ़्रेम रिपेयर',
     'Repairs a broken or loose wooden sofa frame.',
     'सोफ़े का टूटा या ढीला लकड़ी का फ़्रेम ठीक करता है।', 9028),
    ('cp_cupboard_fix', 'Cupboard repair', 'अलमारी रिपेयर',
     'Fixes a cupboard door that does not close, hinges and shelves.',
     'अलमारी का दरवाज़ा, कब्ज़े और शेल्फ़ ठीक करता है।', 9029),
    ('cp_drawer_fix', 'Drawer repair', 'दराज़ रिपेयर',
     'Fixes a drawer that sticks, slides badly or has broken runners.',
     'अटकने वाली या खराब स्लाइड वाली दराज़ को ठीक करता है।', 9030)
)
update public.services s
   set job_type = 'after_inspection',
       category_id = (select id from public.service_categories where code = 'cp_inspection'),
       name_en = m.name_en, name_hi = m.name_hi,
       description_en = m.description_en, description_hi = m.description_hi,
       sort_order = m.sort_order
  from m
 where s.code = m.code;
