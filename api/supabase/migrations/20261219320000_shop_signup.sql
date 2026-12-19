-- Materials engine, slice 2: a shop owner registers a shop from the expert app, uploads documents and waits for
-- staff approval.
--
--   * shop_register / shop_update / shop_add_document / shop_submit / my_shops: the owner's side.
--   * staff_shop_docs / staff_review_document: staff check the papers. Going active still uses the existing
--     staff_set_shop_status (visit, licence note, owner ID last 4 and deposit), so the checks do not change.
--   * Appliance repair is for owners of a verified workshop only: an expert can link (pro_request_link) just to a
--     workshop he owns, and private.pro_can_do_appliance checks that he still owns it. Staff still approve the link.
-- A shop only takes part in anything once staff set it active.

-- ---------------------------------------------------------------------------
-- Apply the details an owner may send. p_data keys (all optional): name, owner_name, phone, email, address, pincode,
-- lat, lng, hours (text), abilities, categories, appliances, gst_no, service_radius_m, delivers, payout_holder,
-- payout_ifsc, payout_upi, payout_account_last4, schedule [{weekday, opens, closes}], pincodes [text].
-- p_open = true while the shop is not active: every field may change. When active only the day-to-day ones may.
-- ---------------------------------------------------------------------------
create function private.shop_apply(p_shop uuid, p_data jsonb, p_open boolean) returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_loc extensions.geography;
  v_has_loc boolean := (p_data ? 'lat') and (p_data ? 'lng');
  v_lat double precision;
  v_lng double precision;
  k text;
  v_open_only text[] := array['name', 'owner_name', 'address', 'pincode', 'lat', 'lng', 'abilities', 'categories',
                              'appliances', 'gst_no', 'payout_holder', 'payout_ifsc', 'payout_upi', 'payout_account_last4'];
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if not p_open then
    foreach k in array v_open_only loop
      if p_data ? k then
        raise exception using errcode = 'P0001', message = 'invalid_step';
      end if;
    end loop;
  end if;

  begin
    if v_has_loc then
      v_lat := (p_data ->> 'lat')::double precision;
      v_lng := (p_data ->> 'lng')::double precision;
      if v_lat not between -90 and 90 or v_lng not between -180 and 180 then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      v_loc := extensions.st_setsrid(extensions.st_makepoint(v_lng, v_lat), 4326)::extensions.geography;
    end if;

    update public.shops s set
      name = case when p_data ? 'name' then btrim(p_data ->> 'name') else s.name end,
      owner_name = case when p_data ? 'owner_name' then nullif(btrim(p_data ->> 'owner_name'), '') else s.owner_name end,
      phone = case when p_data ? 'phone' then btrim(p_data ->> 'phone') else s.phone end,
      email = case when p_data ? 'email' then nullif(lower(btrim(p_data ->> 'email')), '') else s.email end,
      address = case when p_data ? 'address' then btrim(p_data ->> 'address') else s.address end,
      pincode = case when p_data ? 'pincode' then btrim(p_data ->> 'pincode') else s.pincode end,
      location = case when v_has_loc then v_loc else s.location end,
      hours = case when p_data ? 'hours' then nullif(btrim(p_data ->> 'hours'), '') else s.hours end,
      abilities = case when p_data ? 'abilities'
                       then (select array_agg(a) from jsonb_array_elements_text(p_data -> 'abilities') a) else s.abilities end,
      categories = case when p_data ? 'categories'
                        then coalesce((select array_agg(a) from jsonb_array_elements_text(p_data -> 'categories') a), '{}') else s.categories end,
      appliances = case when p_data ? 'appliances'
                        then coalesce((select array_agg(a) from jsonb_array_elements_text(p_data -> 'appliances') a), '{}') else s.appliances end,
      gst_no = case when p_data ? 'gst_no' then nullif(upper(btrim(p_data ->> 'gst_no')), '') else s.gst_no end,
      service_radius_m = case when p_data ? 'service_radius_m' then (p_data ->> 'service_radius_m')::int else s.service_radius_m end,
      delivers = case when p_data ? 'delivers' then (p_data ->> 'delivers')::boolean else s.delivers end,
      payout_holder = case when p_data ? 'payout_holder' then nullif(btrim(p_data ->> 'payout_holder'), '') else s.payout_holder end,
      payout_ifsc = case when p_data ? 'payout_ifsc' then nullif(upper(btrim(p_data ->> 'payout_ifsc')), '') else s.payout_ifsc end,
      payout_upi = case when p_data ? 'payout_upi' then nullif(btrim(p_data ->> 'payout_upi'), '') else s.payout_upi end,
      payout_account_last4 = case when p_data ? 'payout_account_last4'
                                  then nullif(btrim(p_data ->> 'payout_account_last4'), '') else s.payout_account_last4 end
     where s.id = p_shop;

    if p_data ? 'schedule' then
      if jsonb_typeof(p_data -> 'schedule') <> 'array' or jsonb_array_length(p_data -> 'schedule') > 7 then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      delete from public.shop_hours where shop_id = p_shop;
      insert into public.shop_hours (shop_id, weekday, opens, closes)
      select p_shop, (e ->> 'weekday')::smallint, (e ->> 'opens')::time, (e ->> 'closes')::time
        from jsonb_array_elements(p_data -> 'schedule') e;
    end if;
    if p_data ? 'pincodes' then
      if jsonb_typeof(p_data -> 'pincodes') <> 'array' or jsonb_array_length(p_data -> 'pincodes') > 30 then
        raise exception using errcode = 'P0001', message = 'invalid_shop';
      end if;
      delete from public.shop_pincodes where shop_id = p_shop;
      insert into public.shop_pincodes (shop_id, pincode)
      select distinct p_shop, btrim(e) from jsonb_array_elements_text(p_data -> 'pincodes') e;
    end if;
  exception
    when check_violation or invalid_text_representation or not_null_violation or numeric_value_out_of_range
         or datetime_field_overflow or invalid_datetime_format or unique_violation or null_value_not_allowed then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
end;
$$;
revoke all on function private.shop_apply(uuid, jsonb, boolean) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Owner: register a shop (it starts as "applied"; nothing happens until staff approve it)
-- Required keys: name, phone, address, pincode, lat, lng, abilities. Errors: invalid_shop, too_many_shops.
-- ---------------------------------------------------------------------------
create function public.shop_register(p_shop jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_loc extensions.geography;
begin
  if auth.uid() is null or not exists (select 1 from public.profiles where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_shop is null or jsonb_typeof(p_shop) <> 'object' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if (select count(*) from public.shop_members m join public.shops s on s.id = m.shop_id
       where m.user_id = auth.uid() and m.role = 'owner' and m.status = 'active' and s.status <> 'rejected') >= 3 then
    raise exception using errcode = 'P0001', message = 'too_many_shops';
  end if;
  begin
    v_loc := extensions.st_setsrid(extensions.st_makepoint((p_shop ->> 'lng')::double precision,
                                                           (p_shop ->> 'lat')::double precision), 4326)::extensions.geography;
    insert into public.shops (name, address, pincode, location, phone, abilities, created_by, self_registered, status)
    values (btrim(p_shop ->> 'name'), btrim(p_shop ->> 'address'), btrim(p_shop ->> 'pincode'), v_loc,
            btrim(p_shop ->> 'phone'),
            (select array_agg(a) from jsonb_array_elements_text(p_shop -> 'abilities') a),
            auth.uid(), true, 'applied')
    returning id into v_id;
  exception
    when check_violation or invalid_text_representation or not_null_violation or numeric_value_out_of_range
         or null_value_not_allowed or invalid_parameter_value or data_exception then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  insert into public.shop_members (shop_id, user_id, role) values (v_id, auth.uid(), 'owner');
  -- the rest of the details (owner name, email, GST, hours, coverage, payout...) go through the same checks
  perform private.shop_apply(v_id, p_shop - 'name' - 'address' - 'pincode' - 'phone' - 'abilities', true);
  return v_id;
end;
$$;

-- Owner: change shop details. While the shop is not active every field may change; once active only phone, email,
-- hours, coverage radius, delivery and pincodes (the papers and payout details are then changed by staff).
-- Errors: not_found, invalid_shop, invalid_step.
create function public.shop_update(p_shop_id uuid, p_data jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop public.shops;
begin
  if not private.is_shop_member(p_shop_id, true) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_shop from public.shops where id = p_shop_id for update;
  if v_shop.status in ('rejected', 'paused') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  perform private.shop_apply(p_shop_id, p_data, v_shop.status <> 'active');
end;
$$;

-- Owner: record a document the app has just uploaded to shop-docs/<shop id>/<name>.
-- Errors: not_found, invalid_document, invalid_step.
create function public.shop_add_document(p_shop_id uuid, p_kind text, p_path text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
  v_id uuid;
begin
  if not private.is_shop_member(p_shop_id, true) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select status into v_status from public.shops where id = p_shop_id;
  if v_status in ('rejected', 'paused') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_kind is null or p_kind not in ('licence', 'gst', 'id_proof', 'address_proof', 'shopfront', 'bank_proof', 'other')
     or p_path is null or left(p_path, 37) <> p_shop_id::text || '/' or char_length(p_path) > 200
     or (select count(*) from public.shop_documents where shop_id = p_shop_id) >= 12 then
    raise exception using errcode = 'P0001', message = 'invalid_document';
  end if;
  insert into public.shop_documents (shop_id, kind, path) values (p_shop_id, p_kind, p_path) returning id into v_id;
  return v_id;
end;
$$;

-- Documents every shop must send before it can be reviewed.
create function private.shop_missing_documents(p_shop uuid) returns text[]
language sql stable security definer set search_path = ''
as $$
  select coalesce(array_agg(k order by k), '{}')
    from unnest(array['address_proof', 'id_proof', 'shopfront']) k
   where not exists (select 1 from public.shop_documents d where d.shop_id = p_shop and d.kind = k and d.status <> 'rejected')
$$;
revoke all on function private.shop_missing_documents(uuid) from public, anon, authenticated;

-- Owner: send the application for review. Needs the three basic documents, a payout destination and opening hours.
-- Errors: not_found, invalid_step, documents_missing, details_missing.
create function public.shop_submit(p_shop_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.shops;
begin
  if not private.is_shop_member(p_shop_id, true) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v from public.shops where id = p_shop_id for update;
  if v.status not in ('applied', 'verifying') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if cardinality(private.shop_missing_documents(p_shop_id)) > 0 then
    raise exception using errcode = 'P0001', message = 'documents_missing';
  end if;
  if v.owner_name is null or (v.payout_upi is null and (v.payout_ifsc is null or v.payout_account_last4 is null))
     or not exists (select 1 from public.shop_hours where shop_id = p_shop_id) then
    raise exception using errcode = 'P0001', message = 'details_missing';
  end if;
  update public.shops set submitted_at = coalesce(submitted_at, now()) where id = p_shop_id;
end;
$$;

-- Owner: my shops with everything the Shop screen needs.
create function public.my_shops()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', s.id, 'name', s.name, 'address', s.address, 'pincode', s.pincode,
           'lat', extensions.st_y(s.location::extensions.geometry), 'lng', extensions.st_x(s.location::extensions.geometry),
           'phone', s.phone, 'email', s.email, 'hours', s.hours, 'owner_name', s.owner_name, 'gst_no', s.gst_no,
           'abilities', s.abilities, 'categories', s.categories, 'appliances', s.appliances,
           'service_radius_m', s.service_radius_m, 'delivers', s.delivers,
           'status', s.status, 'note', case when s.status in ('rejected', 'paused') then s.note end,
           'submitted_at', s.submitted_at, 'role', m.role,
           'payout_holder', s.payout_holder, 'payout_ifsc', s.payout_ifsc, 'payout_upi', s.payout_upi,
           'payout_account_last4', s.payout_account_last4,
           'schedule', (select coalesce(jsonb_agg(jsonb_build_object('weekday', h.weekday, 'opens', to_char(h.opens, 'HH24:MI'),
                          'closes', to_char(h.closes, 'HH24:MI')) order by h.weekday), '[]'::jsonb)
                          from public.shop_hours h where h.shop_id = s.id),
           'pincodes', (select coalesce(jsonb_agg(p.pincode order by p.pincode), '[]'::jsonb)
                          from public.shop_pincodes p where p.shop_id = s.id),
           'documents', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'kind', d.kind, 'status', d.status,
                          'note', d.note) order by d.created_at), '[]'::jsonb)
                          from public.shop_documents d where d.shop_id = s.id),
           'missing_documents', to_jsonb(private.shop_missing_documents(s.id))
         ) order by s.created_at desc), '[]'::jsonb)
    from public.shop_members m
    join public.shops s on s.id = m.shop_id
   where m.user_id = auth.uid() and m.status = 'active'
$$;

-- ---------------------------------------------------------------------------
-- Staff: review the papers
-- ---------------------------------------------------------------------------
create function public.staff_shop_docs(p_shop_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', d.id, 'kind', d.kind, 'path', d.path, 'status', d.status, 'note', d.note,
                                        'created_at', d.created_at) order by d.created_at)
      from public.shop_documents d where d.shop_id = p_shop_id), '[]'::jsonb);
end;
$$;

-- Staff: accept or reject one document (a rejection needs a note). Errors: not_found, invalid_step.
create function public.staff_review_document(p_doc_id uuid, p_status text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('accepted', 'rejected') or (p_status = 'rejected' and (v_note is null or char_length(v_note) > 300)) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_documents
     set status = p_status, note = v_note, reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_doc_id;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
end;
$$;

-- The staff shop list now also carries the self-registration details.
create or replace function public.staff_shops(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', s.id, 'name', s.name, 'address', s.address, 'pincode', s.pincode,
             'lat', extensions.st_y(s.location::extensions.geometry), 'lng', extensions.st_x(s.location::extensions.geometry),
             'phone', s.phone, 'hours', s.hours, 'abilities', s.abilities, 'appliances', s.appliances,
             'address_proof_kind', s.address_proof_kind, 'status', s.status,
             'owner_name', s.owner_name, 'licence_note', s.licence_note, 'owner_id_last4', s.owner_id_last4,
             'deposit_paise', s.deposit_paise, 'value_cap_paise', s.value_cap_paise,
             'visited_at', s.visited_at, 'note', s.note, 'created_at', s.created_at,
             'self_registered', s.self_registered, 'submitted_at', s.submitted_at, 'email', s.email, 'gst_no', s.gst_no,
             'categories', s.categories, 'service_radius_m', s.service_radius_m, 'delivers', s.delivers,
             'payout_holder', s.payout_holder, 'payout_ifsc', s.payout_ifsc, 'payout_upi', s.payout_upi,
             'payout_account_last4', s.payout_account_last4,
             'documents_total', (select count(*) from public.shop_documents d where d.shop_id = s.id),
             'documents_pending', (select count(*) from public.shop_documents d where d.shop_id = s.id and d.status = 'pending'),
             'missing_documents', to_jsonb(private.shop_missing_documents(s.id))
           ) order by (s.status in ('rejected', 'paused')), (s.submitted_at is null), s.created_at desc)
      from public.shops s
     where p_status is null or s.status = p_status
  ), '[]'::jsonb);
end;
$$;

-- ---------------------------------------------------------------------------
-- Expert-shop links: the owner decides too
-- ---------------------------------------------------------------------------
-- An expert asks to link to a shop. If he owns the shop, his own approval is already given.
-- An expert repairs an appliance only through a workshop he owns: he lists the appliance, the workshop is
-- active and lists it, and the link (approved by staff) covers it. Owning is checked live, so an owner who
-- is removed from the shop loses the right at once.
create or replace function private.pro_can_do_appliance(p_pro uuid, p_type text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (select 1 from public.pro_appliances pa where pa.pro_id = p_pro and pa.appliance_type = p_type)
     and exists (
       select 1 from public.shop_links l join public.shops s on s.id = l.shop_id
        where l.pro_id = p_pro and l.status = 'approved' and s.status = 'active'
          and 'workshop' = any (s.abilities) and p_type = any (l.appliances) and p_type = any (s.appliances)
          and exists (select 1 from public.shop_members m
                       where m.shop_id = s.id and m.user_id = p_pro and m.role = 'owner' and m.status = 'active'))
$$;

create or replace function public.pro_request_link(p_shop_id uuid, p_appliances text[])
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop public.shops;
  v_id uuid;
  v_owner text;
begin
  if not exists (select 1 from public.pros where id = auth.uid() and status not in ('suspended', 'rejected')) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  select * into v_shop from public.shops where id = p_shop_id and status = 'active' and 'workshop' = any (abilities);
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_appliances is null or cardinality(p_appliances) = 0 or not private.appliance_types_valid(p_appliances)
     or not (p_appliances <@ v_shop.appliances)
     or exists (select 1 from unnest(p_appliances) x
                 where not exists (select 1 from public.pro_appliances pa where pa.pro_id = auth.uid() and pa.appliance_type = x)) then
    raise exception using errcode = 'P0001', message = 'invalid_appliances';
  end if;
  if exists (select 1 from public.shop_links where shop_id = p_shop_id and pro_id = auth.uid() and status in ('pending', 'approved', 'paused')) then
    raise exception using errcode = 'P0001', message = 'link_exists';
  end if;
  -- Only the owner of a workshop can offer appliance repair through it.
  if not private.is_shop_member(p_shop_id, true) then
    raise exception using errcode = 'P0001', message = 'not_owner';
  end if;
  v_owner := 'approved';
  insert into public.shop_links (shop_id, pro_id, appliances, owner_status, owner_decided_at)
  values (p_shop_id, auth.uid(), p_appliances, v_owner, case when v_owner = 'approved' then now() end)
  on conflict (shop_id, pro_id) do update
     set status = 'pending', appliances = excluded.appliances, requested_at = now(), decided_at = null, decided_by = null,
         note = null, owner_status = excluded.owner_status, owner_decided_at = excluded.owner_decided_at
  returning id into v_id;
  return v_id;
end;
$$;

-- Staff approve a link only after the shop owner has. (Pause and remove stay staff powers.)
create or replace function public.staff_decide_link(p_link_id uuid, p_status text, p_appliances text[] default null, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_link public.shop_links;
  v_shop public.shops;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_appl text[];
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_link from public.shop_links where id = p_link_id for update;
  if not found or v_link.status = 'removed' then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('approved', 'paused', 'removed') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_status in ('paused', 'removed') and (v_note is null or char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  v_appl := coalesce(p_appliances, v_link.appliances);
  if p_status = 'approved' then
    if v_link.owner_status <> 'approved' then
      raise exception using errcode = 'P0001', message = 'owner_pending';
    end if;
    select * into v_shop from public.shops where id = v_link.shop_id;
    if v_shop.status <> 'active' or not ('workshop' = any (v_shop.abilities)) then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    if cardinality(v_appl) = 0 or not private.appliance_types_valid(v_appl) or not (v_appl <@ v_shop.appliances) then
      raise exception using errcode = 'P0001', message = 'invalid_appliances';
    end if;
  end if;
  update public.shop_links
     set status = p_status, appliances = v_appl, note = coalesce(v_note, note), decided_at = now(), decided_by = auth.uid()
   where id = p_link_id;
end;
$$;

-- The staff link list shows what the owner decided.
create or replace function public.staff_shop_links(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', l.id, 'status', l.status, 'owner_status', l.owner_status, 'appliances', l.appliances, 'note', l.note,
             'requested_at', l.requested_at, 'decided_at', l.decided_at,
             'shop_id', s.id, 'shop_name', s.name, 'shop_address', s.address, 'shop_status', s.status, 'shop_appliances', s.appliances,
             'pro_id', p.id, 'pro_name', p.full_name, 'pro_phone', au.phone, 'pro_level', p.level,
             'pro_appliances', (select coalesce(jsonb_agg(pa.appliance_type), '[]'::jsonb) from public.pro_appliances pa where pa.pro_id = p.id)
           ) order by (l.status <> 'pending'), (l.owner_status <> 'approved'), l.requested_at desc)
      from public.shop_links l
      join public.shops s on s.id = l.shop_id
      join public.pros p on p.id = l.pro_id
      join auth.users au on au.id = p.id
     where l.status <> 'removed' and (p_status is null or l.status = p_status)
  ), '[]'::jsonb);
end;
$$;

-- The expert sees where his request stands.
create or replace function public.pro_appliance_setup()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.pros where id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_a_pro';
  end if;
  return jsonb_build_object(
    'types', (select coalesce(jsonb_agg(pa.appliance_type order by t.sort_order), '[]'::jsonb)
                from public.pro_appliances pa join public.appliance_types t on t.code = pa.appliance_type
               where pa.pro_id = auth.uid()),
    'links', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', l.id, 'shop_id', s.id, 'shop_name', s.name, 'shop_address', s.address, 'status', l.status,
                'owner_status', l.owner_status, 'appliances', l.appliances, 'note', l.note) order by l.requested_at desc), '[]'::jsonb)
                from public.shop_links l join public.shops s on s.id = l.shop_id
               where l.pro_id = auth.uid() and l.status <> 'removed'),
    'shops', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', s.id, 'name', s.name, 'address', s.address, 'hours', s.hours, 'phone', s.phone,
                'appliances', s.appliances) order by s.name), '[]'::jsonb)
                from public.shops s
               where s.status = 'active' and 'workshop' = any (s.abilities) and cardinality(s.appliances) > 0
                 and private.is_shop_member(s.id, true))
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Function privileges
-- ---------------------------------------------------------------------------
revoke execute on function public.shop_register(jsonb), public.shop_update(uuid, jsonb),
  public.shop_add_document(uuid, text, text), public.shop_submit(uuid), public.my_shops(),
  public.staff_shop_docs(uuid), public.staff_review_document(uuid, text, text) from public, anon;
grant execute on function public.shop_register(jsonb), public.shop_update(uuid, jsonb),
  public.shop_add_document(uuid, text, text), public.shop_submit(uuid), public.my_shops(),
  public.staff_shop_docs(uuid), public.staff_review_document(uuid, text, text) to authenticated;
