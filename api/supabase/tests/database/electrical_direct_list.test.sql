-- Proves the electrical direct-booking list: one name per job, no slashes or "and" in a direct name, the services
-- that were merged are off, CCTV is after inspection, and every direct service has a price in all three city tiers.
begin;
create extension if not exists pgtap with schema extensions;
select plan(7);

select is((select count(*)::int from public.services where trade = 'electrical' and job_type = 'quick_fix' and is_active), 24,
  'Electrical has 24 direct services');
select is((select count(*)::int from public.services where trade = 'electrical' and job_type = 'quick_fix' and is_active
            and (name_en like '%/%' or name_en ~* ' and ')), 0, 'and none of their names has a slash or an "and"');
select is((select count(*)::int from public.services where code in
  ('el_fan_slow_noise', 'el_table_fan_repair', 'el_ceiling_light', 'el_socket_board_repair') and is_active), 0,
  'The merged services are switched off');
select is((select job_type::text from public.services where code = 'el_cctv_install'), 'after_inspection',
  'CCTV installation is after inspection');
select is((select count(*)::int from public.services s where s.trade = 'electrical' and s.job_type = 'quick_fix' and s.is_active
            and (select count(*) from public.rate_card r where r.service_id = s.id) <> 3), 0,
  'Every direct service has a price in each of the three city tiers');
select ok(exists (select 1 from public.services where code = 'ap_stabiliser_repair' and trade = 'appliances' and job_type = 'after_inspection'),
  'Stabiliser repair is an appliance repair quoted after inspection');
select is((select count(*)::int from public.services where code in ('el_fan_regulator', 'el_switch_repair', 'el_socket_repair', 'el_mcb_replace', 'el_fuse_replace', 'el_fancy_light') and is_active), 6,
  'Fan regulator repair, switch repair, socket repair, MCB replacement, fuse replacement and fancy light installation are direct');

select * from finish();
rollback;
