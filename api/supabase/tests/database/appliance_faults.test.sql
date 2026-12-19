-- Proves the appliance fault list: every appliance has named faults with a price in each city tier, the old one-line
-- repair services are off, no fault name has a slash or an "and", and the shop time limit is 6 hours for small
-- appliances and 1 day for large ones.
begin;
create extension if not exists pgtap with schema extensions;
select plan(8);

select is((select count(*)::int from public.services where trade = 'appliances' and is_active and appliance_type is not null), 16,
  'There are 16 appliance services');
select is((select string_agg(code, ',' order by code) from public.services where appliance_type = 'ac' and is_active),
  'ap_ac_fix,ap_ac_install,ap_ac_service,ap_ac_uninstall', 'The AC has repair, service, installation and uninstallation');
select is((select count(*)::int from public.appliance_types t where t.is_active
            and not exists (select 1 from public.services s where s.appliance_type = t.code and s.is_active)), 0,
  'Every appliance type has at least one service');
select is((select count(*)::int from public.services where code ~ '^ap_[a-z_]+_repair$' and appliance_type is null and is_active), 0,
  'The old one-line repair services are switched off');
select is((select count(*)::int from public.services s where s.appliance_type is not null and s.is_active
            and (select count(*) from public.rate_card r where r.service_id = s.id) <> 3), 0,
  'Every fault has a price in each of the three city tiers');
select is((select count(*)::int from public.services where appliance_type is not null and is_active
            and (name_en like '%/%' or name_en ~* ' and ')), 0, 'No fault name has a slash or an "and"');
select is((select string_agg(code, ',' order by code) from public.appliance_types where shop_hours = 24), 'ac,fridge,tv,washing_machine',
  'Large appliances get 1 day at the shop');
select ok(exists (select 1 from public.appliance_types where code = 'gas_stove' and shop_hours = 6), 'and a gas stove gets 6 hours');

select * from finish();
rollback;
