-- Proves the plumbing direct-booking list: one name per job, no slash or "and" in a direct name, merged services are off,
-- geyser and water pump repair are appliances, and every direct service has a price in all three city tiers.
begin;
create extension if not exists pgtap with schema extensions;
select plan(6);

select is((select count(*)::int from public.services where trade = 'plumbing' and job_type = 'quick_fix' and is_active), 25,
  'Plumbing has 25 direct services');
select is((select count(*)::int from public.services where trade = 'plumbing' and job_type = 'quick_fix' and is_active
            and (name_en like '%/%' or name_en ~* ' and ')), 0, 'and none of their names has a slash or an "and"');
select is((select count(*)::int from public.services where code in
  ('pl_tap_not_working', 'pl_shower_leak', 'pl_drain_cleaning', 'pl_geyser_repair', 'pl_pump_repair') and is_active), 0,
  'The merged services and the two moved to appliances are switched off');
select is((select count(*)::int from public.services s where s.trade = 'plumbing' and s.job_type = 'quick_fix' and s.is_active
            and (select count(*) from public.rate_card r where r.service_id = s.id) <> 3), 0,
  'Every direct service has a price in each of the three city tiers');
select ok(exists (select 1 from public.services where code = 'ap_water_pump_repair' and trade = 'appliances' and job_type = 'after_inspection')
          and exists (select 1 from public.services where code = 'ap_geyser_repair' and trade = 'appliances' and is_active),
  'Water pump repair and geyser repair are appliance repairs');
select is((select count(*)::int from public.services where code in ('pl_angle_valve', 'pl_float_valve') and is_active), 2,
  'Angle valve and float valve replacement are direct');

select * from finish();
rollback;
