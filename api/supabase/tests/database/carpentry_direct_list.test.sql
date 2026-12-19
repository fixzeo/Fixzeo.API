-- Proves the carpentry direct-booking list: one name per job, no slash or "and" in a direct name, the jobs that need a
-- look first are quoted after inspection, TV wall mounting lives in electrical only, and every direct service has a
-- price in all three city tiers.
begin;
create extension if not exists pgtap with schema extensions;
select plan(6);

select is((select count(*)::int from public.services where trade = 'carpentry' and job_type = 'quick_fix' and is_active), 24,
  'Carpentry has 24 direct services: the 15 carpentry jobs and the 9 assembly jobs');
select is((select count(*)::int from public.services where trade = 'carpentry' and job_type = 'quick_fix' and is_active
            and (name_en like '%/%' or name_en ~* ' and ')), 0, 'and none of their names has a slash or an "and"');
select is((select count(*)::int from public.services where code in
  ('cp_door_not_closing', 'cp_door_squeak', 'cp_door_closer', 'cp_door_install', 'cp_bed_repair', 'cp_chair_repair',
   'cp_table_repair', 'cp_sofa_frame', 'cp_cupboard_fix', 'cp_drawer_fix')
   and job_type = 'after_inspection' and is_active), 10, 'Ten repair and fitting jobs are quoted after inspection');
select is((select count(*)::int from public.services where code in ('cp_wall_hanger', 'cp_tv_mount', 'cp_cupboard_lock') and is_active), 0,
  'The merged services and the carpentry TV mount are switched off');
select ok(exists (select 1 from public.services where code = 'el_tv_mount' and is_active), 'TV wall installation stays in electrical');
select is((select count(*)::int from public.services s where s.trade = 'carpentry' and s.is_active and s.job_type <> 'diagnose_and_fix'
            and (select count(*) from public.rate_card r where r.service_id = s.id) <> 3), 0,
  'Every carpentry service has a price in each of the three city tiers');

select * from finish();
rollback;
