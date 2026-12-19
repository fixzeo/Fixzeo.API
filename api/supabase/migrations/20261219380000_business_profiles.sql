-- Business profiles on a personal account.
--
-- A person signs in once (one profile) and may add businesses to that account: a material shop and/or an appliance
-- repair workshop, up to 3 in all. They already live in shops + shop_members (the person is the owner), each with its own
-- stock, prices, hours, orders and documents, and none of them needs an expert profile. This migration only tightens
-- what a business is when it is registered:
--   * a new business has exactly ONE type: 'parts' (material shop) or 'workshop' (appliance repair workshop). Only staff
--     can make one shop do both, as the older shops do;
--   * a workshop must say which appliances it repairs;
--   * the same business cannot be registered twice: the same name (any case) and pincode with the same type is refused
--     (a rejected one does not count, so it can be registered again after fixing it).
-- Errors added to shop_register: duplicate_shop, workshop_needs_appliances. (invalid_shop now also covers a type that is
-- not exactly one of the two.)

create or replace function public.shop_register(p_shop jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_loc extensions.geography;
  v_abilities text[];
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_shop is null or jsonb_typeof(p_shop) <> 'object' or jsonb_typeof(p_shop -> 'abilities') is distinct from 'array' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  v_abilities := (select array_agg(a) from jsonb_array_elements_text(p_shop -> 'abilities') a);
  if cardinality(v_abilities) is distinct from 1 or v_abilities[1] not in ('parts', 'workshop') then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if (select count(*) from public.shop_members m join public.shops s on s.id = m.shop_id
       where m.user_id = auth.uid() and m.role = 'owner' and m.status = 'active' and s.status <> 'rejected') >= 3 then
    raise exception using errcode = 'P0001', message = 'too_many_shops';
  end if;
  if v_abilities[1] = 'workshop'
     and (jsonb_typeof(p_shop -> 'appliances') is distinct from 'array' or jsonb_array_length(p_shop -> 'appliances') = 0) then
    raise exception using errcode = 'P0001', message = 'workshop_needs_appliances';
  end if;
  if exists (select 1 from public.shops s
              where s.status <> 'rejected' and s.abilities && v_abilities
                and lower(btrim(s.name)) = lower(btrim(coalesce(p_shop ->> 'name', '')))
                and s.pincode = btrim(coalesce(p_shop ->> 'pincode', ''))) then
    raise exception using errcode = 'P0001', message = 'duplicate_shop';
  end if;
  begin
    v_loc := extensions.st_setsrid(extensions.st_makepoint((p_shop ->> 'lng')::double precision,
                                                           (p_shop ->> 'lat')::double precision), 4326)::extensions.geography;
    insert into public.shops (name, address, pincode, location, phone, abilities, created_by, self_registered, status)
    values (btrim(p_shop ->> 'name'), btrim(p_shop ->> 'address'), btrim(p_shop ->> 'pincode'), v_loc,
            btrim(p_shop ->> 'phone'), v_abilities, auth.uid(), true, 'applied')
    returning id into v_id;
  exception
    when check_violation or invalid_text_representation or not_null_violation or numeric_value_out_of_range
         or null_value_not_allowed or invalid_parameter_value or data_exception then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  insert into public.shop_members (shop_id, user_id, role) values (v_id, auth.uid(), 'owner');
  perform private.shop_apply(v_id, p_shop - 'name' - 'address' - 'pincode' - 'phone' - 'abilities', true);
  return v_id;
end;
$$;

-- An owner cannot turn a one-type business into a two-type one by editing it; staff can.
create function private.shops_one_type_for_owners() returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if cardinality(new.abilities) > 1 and cardinality(old.abilities) = 1 and not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  return new;
end;
$$;
revoke all on function private.shops_one_type_for_owners() from public, anon, authenticated;
create trigger shops_one_type_for_owners before update of abilities on public.shops
  for each row execute function private.shops_one_type_for_owners();
