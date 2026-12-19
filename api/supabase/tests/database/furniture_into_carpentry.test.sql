-- Proves furniture assembly now lives inside carpentry: no active service or group is left on the old trade, the kept
-- direct jobs are carpentry jobs with plain names, wardrobes and racks are quoted after inspection, and every
-- carpentry service has a price in each of the three city tiers.
begin;
create extension if not exists pgtap with schema extensions;
select plan(8);

select is((select count(*)::int from public.services where trade = 'furniture_assembly' and is_active), 0,
  'No active service is left on the furniture assembly trade');
select is((select count(*)::int from public.service_categories where trade = 'furniture_assembly' and is_active), 0,
  'and no active group');
select is((select count(*)::int from public.services where code in
  ('fa_single_bed', 'fa_double_bed', 'fa_bunk_bed', 'fa_loft_bed', 'fa_diwan', 'fa_sofa', 'fa_shoe_cabinet', 'fa_cabinet', 'fa_dressing_table')
  and trade = 'carpentry' and job_type = 'quick_fix' and is_active), 9, 'Nine assembly jobs are direct carpentry jobs');
select is((select count(*)::int from public.services where code in
  ('fa_wardrobe_1', 'fa_wardrobe_2', 'fa_wardrobe_3', 'fa_wardrobe_4', 'fa_rack')
  and trade = 'carpentry' and job_type = 'after_inspection' and is_active), 5, 'Wardrobes and racks are quoted after inspection');
select is((select count(*)::int from public.services where code in
  ('fa_l_sofa', 'fa_sofa_cum_bed', 'fa_recliner', 'fa_chair', 'fa_dining_table', 'fa_dining_set', 'fa_study_table', 'fa_coffee_table',
   'fa_tv_unit', 'fa_kids_desk', 'fa_baby_cot', 'fa_mandir', 'fa_outdoor_set', 'fa_bookshelf', 'fa_shoe_rack', 'fa_utensil_rack') and is_active), 0,
  'The removed furniture jobs are switched off');
select is((select count(*)::int from public.services where trade = 'carpentry' and is_active
            and (name_en like '%/%' or name_en ~* ' and ')), 0, 'No carpentry service name has a slash or an "and"');
select is((select count(*)::int from public.services where trade = 'carpentry' and is_active and job_type = 'quick_fix'), 24,
  'Carpentry has 24 direct services');
select is((select count(*)::int from public.services s where s.trade = 'carpentry' and s.is_active and s.job_type <> 'diagnose_and_fix'
            and (select count(*) from public.rate_card r where r.service_id = s.id) <> 3), 0,
  'Every carpentry service has a price in each of the three city tiers');

select * from finish();
rollback;
