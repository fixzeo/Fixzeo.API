-- Furniture assembly is no longer a trade of its own: what is kept moves into carpentry.
--
--   * Kept as direct jobs: single bed, double bed, bunk bed, loft bed, diwan, sofa, shoe cabinet, cabinet, dressing table.
--   * Quoted after inspection: the four wardrobe sizes, and one "Rack assembly" (replaces bookshelf, shoe rack and
--     utensil rack).
--   * Removed: children's bed (same job as a bed), L-shaped sofa, sofa cum bed, recliner, chair, office chair, dining
--     table, dining set, study table, coffee table, TV unit, TV bench, kids study desk, baby cot, mandir, pooja shelf,
--     outdoor table set and the furniture inspection visit (carpentry has its own).
--   * The twelve after-inspection furniture services move into carpentry's after-inspection group, with no slash in a name.
-- Removed services are switched off, not deleted, so old bookings keep their lines. The enum value furniture_assembly
-- stays in the database (a value cannot be dropped) but nothing uses it any more: experts and bookings that had it are
-- moved to carpentry.
-- The prices of the new services are a first guess and are set again when the price list is reviewed.

-- ---------------------------------------------------------------- experts and bookings
update public.pros
   set trades = (select array_agg(distinct t) from unnest(array_remove(trades, 'furniture_assembly') || array['carpentry']::public.trade[]) t)
 where 'furniture_assembly' = any (trades);
update public.cases set trade = 'carpentry' where trade = 'furniture_assembly';

-- ---------------------------------------------------------------- removed
update public.services set is_active = false
 where code in ('fa_kids_bed', 'fa_l_sofa', 'fa_sofa_cum_bed', 'fa_recliner', 'fa_chair', 'fa_office_chair', 'fa_dining_table',
                'fa_dining_set', 'fa_study_table', 'fa_coffee_table', 'fa_tv_unit', 'fa_tv_bench', 'fa_kids_desk', 'fa_baby_cot',
                'fa_mandir', 'fa_pooja_shelf', 'fa_outdoor_set', 'fa_inspection_visit',
                'fa_bookshelf', 'fa_shoe_rack', 'fa_utensil_rack');

-- ---------------------------------------------------------------- one carpentry group for the kept direct jobs
insert into public.service_categories (code, trade, name_en, name_hi, sort_order)
values ('cp_assembly', 'carpentry', 'Assembly', 'फ़र्नीचर जोड़ना', 30)
on conflict (code) do nothing;

update public.services s
   set trade = 'carpentry',
       category_id = (select id from public.service_categories where code = 'cp_assembly'),
       name_en = m.name_en, name_hi = m.name_hi, sort_order = m.sort_order
  from (values
    ('fa_single_bed', 'Single bed assembly', 'सिंगल बेड जोड़ना', 3001),
    ('fa_double_bed', 'Double bed assembly', 'डबल बेड जोड़ना', 3002),
    ('fa_bunk_bed', 'Bunk bed assembly', 'बंक बेड जोड़ना', 3003),
    ('fa_diwan', 'Diwan assembly', 'दीवान जोड़ना', 3005),
    ('fa_sofa', 'Sofa assembly', 'सोफ़ा जोड़ना', 3006),
    ('fa_shoe_cabinet', 'Shoe cabinet assembly', 'जूता कैबिनेट जोड़ना', 3007),
    ('fa_cabinet', 'Cabinet assembly', 'कैबिनेट जोड़ना', 3008),
    ('fa_dressing_table', 'Dressing table assembly', 'ड्रेसिंग टेबल जोड़ना', 3009)
  ) as m (code, name_en, name_hi, sort_order)
 where s.code = m.code;

-- Loft bed is split from the bunk bed (same price).
with src as (
  select s.id, s.category_id from public.services s where s.code = 'fa_bunk_bed'
), ins as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, sort_order)
  select 'fa_loft_bed', 'carpentry', 'quick_fix'::public.job_type, src.category_id, 'Loft bed assembly', 'लॉफ़्ट बेड जोड़ना', 3004
    from src
  on conflict (code) do nothing
  returning id
)
insert into public.rate_card (service_id, city_tier, price_paise)
select ins.id, rc.city_tier, rc.price_paise
  from ins cross join public.rate_card rc
 where rc.service_id = (select id from src);

-- ---------------------------------------------------------------- moved to carpentry's after-inspection group
with m (code, name_en, name_hi, description_en, description_hi, sort_order) as (
  values
    ('fa_wardrobe_1', 'One door wardrobe assembly', 'एक दरवाज़े की अलमारी जोड़ना',
     'Assembles a one door wardrobe. The expert looks at the pieces and the room first.',
     'एक दरवाज़े की अलमारी जोड़ना। एक्सपर्ट पहले सामान और कमरा देखता है।', 9031),
    ('fa_wardrobe_2', 'Two door wardrobe assembly', 'दो दरवाज़े की अलमारी जोड़ना',
     'Assembles a two door wardrobe. The expert looks at the pieces and the room first.',
     'दो दरवाज़े की अलमारी जोड़ना। एक्सपर्ट पहले सामान और कमरा देखता है।', 9032),
    ('fa_wardrobe_3', 'Three door wardrobe assembly', 'तीन दरवाज़े की अलमारी जोड़ना',
     'Assembles a three door wardrobe. The expert looks at the pieces and the room first.',
     'तीन दरवाज़े की अलमारी जोड़ना। एक्सपर्ट पहले सामान और कमरा देखता है।', 9033),
    ('fa_wardrobe_4', 'Four door wardrobe assembly', 'चार दरवाज़े की अलमारी जोड़ना',
     'Assembles a four door wardrobe. The expert looks at the pieces and the room first.',
     'चार दरवाज़े की अलमारी जोड़ना। एक्सपर्ट पहले सामान और कमरा देखता है।', 9034)
)
update public.services s
   set trade = 'carpentry', job_type = 'after_inspection',
       category_id = (select id from public.service_categories where code = 'cp_inspection'),
       name_en = m.name_en, name_hi = m.name_hi,
       description_en = m.description_en, description_hi = m.description_hi, sort_order = m.sort_order
  from m
 where s.code = m.code;

update public.services s
   set trade = 'carpentry',
       category_id = (select id from public.service_categories where code = 'cp_inspection'),
       name_en = m.name_en, name_hi = m.name_hi, sort_order = m.sort_order
  from (values
    ('fa_hydraulic_bed', 'Hydraulic bed assembly', 'हाइड्रोलिक बेड जोड़ना', 9040),
    ('fa_murphy_bed', 'Murphy bed installation', 'मर्फ़ी बेड लगाना', 9041),
    ('fa_gym_equipment', 'Gym equipment assembly', 'जिम का सामान जोड़ना', 9042),
    ('fa_modular_sofa', 'Modular sofa system', 'मॉड्यूलर सोफ़ा सिस्टम', 9043),
    ('fa_home_office', 'Complete home office setup', 'पूरा होम ऑफ़िस सेटअप', 9044),
    ('fa_swing', 'Swing installation', 'झूला लगाना', 9045),
    ('fa_recliner_repair', 'Recliner mechanism repair', 'रिक्लाइनर मैकेनिज़्म रिपेयर', 9046),
    ('fa_sofa_bed_repair', 'Sofa bed mechanism repair', 'सोफ़ा बेड मैकेनिज़्म रिपेयर', 9047),
    ('fa_glass_furniture', 'Glass furniture assembly', 'कांच का फ़र्नीचर जोड़ना', 9048),
    ('fa_office_bulk', 'Office bulk setup', 'ऑफ़िस का बड़ा सेटअप', 9049),
    ('fa_sliding_wardrobe', 'Sliding wardrobe door repair', 'स्लाइडिंग अलमारी दरवाज़ा रिपेयर', 9050),
    ('fa_polish', 'Furniture polish', 'फ़र्नीचर पॉलिश', 9051)
  ) as m (code, name_en, name_hi, sort_order)
 where s.code = m.code;

-- ---------------------------------------------------------------- Rack assembly (new, after inspection)
with s (code, name_en, name_hi, description_en, description_hi, sort_order, t1, t2, t3) as (
  values ('fa_rack', 'Rack assembly', 'रैक जोड़ना',
          'Assembles a rack: shoe rack, utensil rack or bookshelf. The expert looks at the pieces first.',
          'रैक जोड़ना: जूता रैक, बर्तन रैक या बुकशेल्फ़। एक्सपर्ट पहले सामान देखता है।', 9035, 199, 149, 109)
), inserted as (
  insert into public.services (code, trade, job_type, category_id, name_en, name_hi, description_en, description_hi, sort_order)
  select s.code, 'carpentry', 'after_inspection'::public.job_type, c.id, s.name_en, s.name_hi, s.description_en, s.description_hi, s.sort_order
    from s join public.service_categories c on c.code = 'cp_inspection'
  on conflict (code) do nothing
  returning id, code
)
insert into public.rate_card (service_id, city_tier, price_paise)
select i.id, t.tier, (case t.tier when 1 then s.t1 when 2 then s.t2 else s.t3 end) * 100
  from inserted i join s on s.code = i.code
 cross join (values (1), (2), (3)) as t (tier)
on conflict (service_id, city_tier) do nothing;

-- ---------------------------------------------------------------- two slash names in carpentry's after-inspection group
update public.services set name_en = 'Heavy door installation', name_hi = 'भारी दरवाज़ा लगाना' where code = 'cp_security_door';
update public.services set name_en = 'Door frame repair', name_hi = 'दरवाज़े की चौखट रिपेयर' where code = 'cp_door_frame';

-- ---------------------------------------------------------------- the old furniture groups are switched off
update public.service_categories set is_active = false
 where trade = 'furniture_assembly';
