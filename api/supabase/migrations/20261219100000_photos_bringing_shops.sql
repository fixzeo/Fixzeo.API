-- Photos on bookings, parts the expert brings, and registered partner shops.
--
--   * case-photos (private bucket) + case_photos: the customer adds up to 4 photos (the problem, the model
--     sticker) so the expert sees the issue before he sets off. Only the customer, the expert on the job
--     (and his teammates) and staff can see them.
--   * job_bring: parts the expert says he is bringing. A hint only: it is never billed; only parts on the
--     approved quote are. The customer sees it while the expert is on the way.
--   * shops: registered partner shops (a parts counter and/or an appliance workshop). Staff register and
--     verify them (visit, licence, owner ID last 4, deposit). Customers cannot see the table.
--   * pro_nearby_shops: active parts shops close to the way from the expert to the home, smallest detour first.

-- ---------------------------------------------------------------------------
-- Customer photos
-- ---------------------------------------------------------------------------
create table public.case_photos (
  id uuid primary key default gen_random_uuid(),
  case_id uuid not null references public.cases (id) on delete cascade,
  path text not null,
  kind text not null check (kind in ('problem', 'model_sticker')),
  created_at timestamptz not null default now()
);
create index case_photos_case_idx on public.case_photos (case_id, created_at);

revoke all on public.case_photos from anon, authenticated;
grant select on public.case_photos to authenticated;
alter table public.case_photos enable row level security;
-- Is the signed-in expert (or a teammate going along) on a live job for this case?
create function private.is_on_case(p_case uuid) returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.jobs j
     where j.case_id = p_case and j.status <> 'cancelled'
       and (j.pro_id = auth.uid()
            or exists (select 1 from public.job_partners jp
                        where jp.job_id = j.id and jp.pro_id = auth.uid() and jp.status = 'active'))
  )
$$;
revoke all on function private.is_on_case(uuid) from public, anon;
grant execute on function private.is_on_case(uuid) to authenticated;

create policy "Customer, expert on the job and staff read case photos" on public.case_photos
  for select to authenticated
  using (
    (select private.is_staff())
    or exists (select 1 from public.cases c where c.id = case_id and c.customer_id = (select auth.uid()))
    or (select private.is_on_case(case_id))
  );

-- A file in case-photos is <customer id>/<case id>/<name>. Readable by who may see that case.
create function private.can_read_case_photo(p_name text) returns boolean
language sql stable security definer set search_path = ''
as $$
  select private.is_staff()
      or (storage.foldername(p_name))[1] = auth.uid()::text
      or private.is_on_case(((storage.foldername(p_name))[2])::uuid)
$$;
revoke all on function private.can_read_case_photo(text) from public, anon;
grant execute on function private.can_read_case_photo(text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('case-photos', 'case-photos', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create policy "Customers upload case photos into their own folder" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'case-photos' and (storage.foldername(name))[1] = (select auth.uid())::text);
create policy "Read case photos you may see" on storage.objects
  for select to authenticated
  using (bucket_id = 'case-photos' and (select private.can_read_case_photo(name)));

-- Customer: link photos the app has just uploaded. p_items: [{"path": "<uid>/<case id>/x.jpg", "kind": "problem"}]
-- Errors: not_found, invalid_step (the booking is finished), invalid_photos (bad path or kind, or more than 4 in all).
create function public.add_case_photos(p_case_id uuid, p_items jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_prefix text := auth.uid()::text || '/' || p_case_id::text || '/';
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid();
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_case.status in ('completed', 'closed', 'cancelled', 'lost') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 4
     or exists (
       select 1 from jsonb_array_elements(p_items) e
        where jsonb_typeof(e) <> 'object'
           or left(coalesce(e ->> 'path', ''), char_length(v_prefix)) <> v_prefix
           or char_length(e ->> 'path') > 200
           or coalesce(e ->> 'kind', '') not in ('problem', 'model_sticker')
     )
     or (select count(*) from public.case_photos where case_id = p_case_id) + jsonb_array_length(p_items) > 4 then
    raise exception using errcode = 'P0001', message = 'invalid_photos';
  end if;
  insert into public.case_photos (case_id, path, kind)
  select p_case_id, e ->> 'path', e ->> 'kind' from jsonb_array_elements(p_items) e;
end;
$$;

-- ---------------------------------------------------------------------------
-- Parts the expert brings (a hint, never billed)
-- ---------------------------------------------------------------------------
create table public.job_bring (
  job_id uuid not null references public.jobs (id) on delete cascade,
  part_id uuid not null references public.parts (id) on delete restrict,
  quantity smallint not null check (quantity between 1 and 10),
  primary key (job_id, part_id)
);
revoke all on public.job_bring from anon, authenticated;
alter table public.job_bring enable row level security;

-- Pro: replace the list of parts he is bringing to this job (0 to 10 parts).
-- Errors: not_found, invalid_step, invalid_items.
create function public.set_bringing(p_job_id uuid, p_parts jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_ok int;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_job.status not in ('accepted', 'en_route', 'arrived', 'started') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  select * into v_case from public.cases where id = v_job.case_id;
  if p_parts is null or jsonb_typeof(p_parts) <> 'array' or jsonb_array_length(p_parts) > 10
     or exists (
       select 1 from jsonb_array_elements(p_parts) e
        where jsonb_typeof(e) <> 'object'
           or coalesce(e ->> 'part_id', '') !~ '^[0-9a-fA-F-]{36}$'
           or coalesce(e ->> 'quantity', '') !~ '^[0-9]{1,2}$'
           or (e ->> 'quantity')::int not between 1 and 10
     ) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;
  select count(pt.id) into v_ok
    from jsonb_array_elements(p_parts) e
    left join public.parts pt on pt.id = (e ->> 'part_id')::uuid and pt.is_active and pt.trade = v_case.trade;
  if (select count(distinct e ->> 'part_id') from jsonb_array_elements(p_parts) e) <> jsonb_array_length(p_parts)
     or v_ok <> jsonb_array_length(p_parts) then
    raise exception using errcode = 'P0001', message = 'invalid_items';
  end if;

  delete from public.job_bring where job_id = p_job_id;
  insert into public.job_bring (job_id, part_id, quantity)
  select p_job_id, (e ->> 'part_id')::uuid, (e ->> 'quantity')::int from jsonb_array_elements(p_parts) e;
end;
$$;

-- ---------------------------------------------------------------------------
-- Partner shops
-- ---------------------------------------------------------------------------
create table public.shops (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 2 and 80),
  address text not null check (char_length(address) between 5 and 300),
  pincode text not null check (pincode ~ '^[1-9][0-9]{5}$'),
  location extensions.geography (point, 4326) not null,
  phone text not null check (phone ~ '^[6-9][0-9]{9}$'),
  hours text check (char_length(hours) <= 120),
  abilities text[] not null check (cardinality(abilities) >= 1 and abilities <@ array['parts', 'workshop']),
  status text not null default 'applied' check (status in ('applied', 'verifying', 'active', 'paused', 'rejected')),
  owner_name text check (char_length(owner_name) <= 80),
  licence_note text check (char_length(licence_note) <= 200),
  owner_id_last4 text check (owner_id_last4 ~ '^[0-9A-Z]{4}$'),
  deposit_paise integer not null default 0 check (deposit_paise >= 0),
  visited_at timestamptz,
  note text check (char_length(note) <= 500),
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index shops_status_idx on public.shops (status);
create index shops_location_idx on public.shops using gist (location);
create trigger shops_updated_at before update on public.shops
  for each row execute function private.set_updated_at();

revoke all on public.shops from anon, authenticated;
alter table public.shops enable row level security;
create policy "Staff read shops" on public.shops for select to authenticated using ((select private.is_staff()));
grant select on public.shops to authenticated;

create function public.staff_shops(p_status text default null)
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
             'phone', s.phone, 'hours', s.hours, 'abilities', s.abilities, 'status', s.status,
             'owner_name', s.owner_name, 'licence_note', s.licence_note, 'owner_id_last4', s.owner_id_last4,
             'deposit_paise', s.deposit_paise, 'visited_at', s.visited_at, 'note', s.note, 'created_at', s.created_at
           ) order by (s.status in ('rejected', 'paused')), s.created_at desc)
      from public.shops s
     where p_status is null or s.status = p_status
  ), '[]'::jsonb);
end;
$$;

-- Staff: add a shop (p_id null) or change one. p_shop keys: name, address, pincode, lat, lng, phone, hours,
-- abilities (array), owner_name, licence_note, owner_id_last4, deposit_paise, visited (true sets the visit time).
-- Errors: not_found, invalid_shop.
create function public.staff_save_shop(p_id uuid, p_shop jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := p_id;
  v_lat double precision;
  v_lng double precision;
  v_abilities text[];
  v_loc extensions.geography;
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_shop is null or jsonb_typeof(p_shop) <> 'object' then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  begin
    v_lat := (p_shop ->> 'lat')::double precision;
    v_lng := (p_shop ->> 'lng')::double precision;
    select array_agg(a) into v_abilities from jsonb_array_elements_text(coalesce(p_shop -> 'abilities', '[]'::jsonb)) a;
  exception when others then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  if v_lat is null or v_lng is null or v_lat not between -90 and 90 or v_lng not between -180 and 180 then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  v_loc := extensions.st_setsrid(extensions.st_makepoint(v_lng, v_lat), 4326)::extensions.geography;

  begin
    if v_id is null then
      insert into public.shops (name, address, pincode, location, phone, hours, abilities, owner_name, licence_note,
                                owner_id_last4, deposit_paise, visited_at, created_by)
      values (btrim(p_shop ->> 'name'), btrim(p_shop ->> 'address'), btrim(p_shop ->> 'pincode'), v_loc,
              btrim(p_shop ->> 'phone'), nullif(btrim(coalesce(p_shop ->> 'hours', '')), ''), v_abilities,
              nullif(btrim(coalesce(p_shop ->> 'owner_name', '')), ''), nullif(btrim(coalesce(p_shop ->> 'licence_note', '')), ''),
              nullif(upper(btrim(coalesce(p_shop ->> 'owner_id_last4', ''))), ''),
              coalesce((p_shop ->> 'deposit_paise')::int, 0),
              case when (p_shop ->> 'visited') = 'true' then now() end, auth.uid())
      returning id into v_id;
    else
      update public.shops set
             name = btrim(p_shop ->> 'name'), address = btrim(p_shop ->> 'address'), pincode = btrim(p_shop ->> 'pincode'),
             location = v_loc, phone = btrim(p_shop ->> 'phone'),
             hours = nullif(btrim(coalesce(p_shop ->> 'hours', '')), ''), abilities = v_abilities,
             owner_name = nullif(btrim(coalesce(p_shop ->> 'owner_name', '')), ''),
             licence_note = nullif(btrim(coalesce(p_shop ->> 'licence_note', '')), ''),
             owner_id_last4 = nullif(upper(btrim(coalesce(p_shop ->> 'owner_id_last4', ''))), ''),
             deposit_paise = coalesce((p_shop ->> 'deposit_paise')::int, 0),
             visited_at = case when (p_shop ->> 'visited') = 'true' then coalesce(visited_at, now()) else visited_at end
       where id = v_id;
      if not found then
        raise exception using errcode = 'P0001', message = 'not_found';
      end if;
    end if;
  exception
    when check_violation or invalid_text_representation or not_null_violation or numeric_value_out_of_range then
      raise exception using errcode = 'P0001', message = 'invalid_shop';
  end;
  return v_id;
end;
$$;

-- Staff: move a shop along. A shop goes active only after a visit, with a licence note, an owner ID and a deposit.
-- Errors: not_found, invalid_step (a bad move, or an active shop missing its checks), invalid_shop (a rejection needs a note).
create function public.staff_set_shop_status(p_id uuid, p_status text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.shops;
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if not (select private.is_staff()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v from public.shops where id = p_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('verifying', 'active', 'paused', 'rejected') or v.status = 'rejected' then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_status in ('paused', 'rejected') and (v_note is null or char_length(v_note) > 500) then
    raise exception using errcode = 'P0001', message = 'invalid_shop';
  end if;
  if p_status = 'active' and (v.visited_at is null or v.licence_note is null or v.owner_id_last4 is null or v.deposit_paise <= 0) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shops set status = p_status, note = coalesce(v_note, note) where id = p_id;
end;
$$;

-- Pro: active parts shops near the way from where he is to the home, smallest detour first (at most 5, within 3 km of the way).
-- Without a recent position it lists shops within 3 km of the home. Never shows the customer's address.
-- Errors: not_found.
create function public.pro_nearby_shops(p_job_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_home extensions.geography;
  v_from extensions.geography;
  v_line extensions.geography;
begin
  select h.location,
         case when p.last_location_at > now() - interval '10 minutes' then p.last_location end
    into v_home, v_from
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    join public.pros p on p.id = j.pro_id
   where j.id = p_job_id and j.pro_id = auth.uid() and j.status in ('accepted', 'en_route', 'arrived', 'started');
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_home is null then
    return '[]'::jsonb;
  end if;
  if v_from is not null then
    v_line := extensions.st_makeline(v_from::extensions.geometry, v_home::extensions.geometry)::extensions.geography;
  end if;

  return coalesce((
    select jsonb_agg(r.j order by r.detour)
      from (
        select jsonb_build_object(
                 'id', s.id, 'name', s.name, 'address', s.address, 'phone', s.phone, 'hours', s.hours,
                 'abilities', s.abilities,
                 'distance_m', round(extensions.st_distance(s.location, coalesce(v_from, v_home))),
                 'detour_m', round(case when v_from is not null
                                        then extensions.st_distance(v_from, s.location) + extensions.st_distance(s.location, v_home)
                                             - extensions.st_distance(v_from, v_home)
                                        else 2 * extensions.st_distance(s.location, v_home) end)
               ) as j,
               case when v_from is not null
                    then extensions.st_distance(v_from, s.location) + extensions.st_distance(s.location, v_home)
                         - extensions.st_distance(v_from, v_home)
                    else 2 * extensions.st_distance(s.location, v_home) end as detour
          from public.shops s
         where s.status = 'active' and 'parts' = any (s.abilities)
           and extensions.st_distance(s.location, coalesce(v_line, v_home)) <= 3000
         order by detour
         limit 5
      ) r
  ), '[]'::jsonb);
end;
$$;

revoke execute on function public.add_case_photos(uuid, jsonb), public.set_bringing(uuid, jsonb),
  public.staff_shops(text), public.staff_save_shop(uuid, jsonb), public.staff_set_shop_status(uuid, text, text),
  public.pro_nearby_shops(uuid) from public, anon;
grant execute on function public.add_case_photos(uuid, jsonb), public.set_bringing(uuid, jsonb),
  public.staff_shops(text), public.staff_save_shop(uuid, jsonb), public.staff_set_shop_status(uuid, text, text),
  public.pro_nearby_shops(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Pro jobs: now with the customer's photos and the parts he said he brings.
-- ---------------------------------------------------------------------------
create or replace function public.pro_jobs()
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'job_id', j.id,
           'role', case when j.pro_id = auth.uid() then 'lead' else 'partner' end,
           'status', j.status,
           'trade', c.trade,
           'job_type', c.job_type,
           'case_status', c.status,
           'requested_now', c.requested_now and j.next_visit_start is null,
           'slot_start', coalesce(j.next_visit_start, c.slot_start),
           'estimate_paise', case when j.pro_id = auth.uid() then c.estimate_paise end,
           'description', c.description,
           'customer_name', split_part(coalesce(pr.full_name, ''), ' ', 1),
           'address', h.address_line || coalesce(', ' || h.landmark, '') || ' - ' || h.pincode,
           'items', (select coalesce(jsonb_agg(jsonb_build_object(
                       'name_en', s.name_en, 'name_hi', s.name_hi, 'quantity', ci.quantity) order by s.sort_order), '[]'::jsonb)
                       from public.case_items ci join public.services s on s.id = ci.service_id
                      where ci.case_id = c.id),
           'quote_total_paise', case when j.pro_id = auth.uid() then c.quote_total_paise end,
           'quote_note', c.quote_note,
           'quote', (select coalesce(jsonb_agg(jsonb_build_object(
                       'service_id', qi.service_id, 'name_en', s.name_en, 'name_hi', s.name_hi,
                       'quantity', qi.quantity, 'unit_price_paise', qi.unit_price_paise) order by s.sort_order), '[]'::jsonb)
                       from public.quote_items qi join public.services s on s.id = qi.service_id
                      where qi.case_id = c.id and j.pro_id = auth.uid()),
           'quote_parts', (select coalesce(jsonb_agg(jsonb_build_object(
                       'part_id', qp.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                       'quantity', qp.quantity, 'unit_price_paise', qp.unit_price_paise) order by pt.sort_order), '[]'::jsonb)
                       from public.quote_parts qp join public.parts pt on pt.id = qp.part_id
                      where qp.case_id = c.id and j.pro_id = auth.uid()),
           'advice_only', c.advice_only,
           'photos', (select coalesce(jsonb_agg(jsonb_build_object('path', cp.path, 'kind', cp.kind) order by cp.created_at), '[]'::jsonb)
                        from public.case_photos cp where cp.case_id = c.id),
           'bringing', (select coalesce(jsonb_agg(jsonb_build_object(
                          'part_id', jb.part_id, 'name_en', pt.name_en, 'name_hi', pt.name_hi,
                          'quantity', jb.quantity, 'price_paise', pr.price_paise) order by pt.sort_order), '[]'::jsonb)
                        from public.job_bring jb
                        join public.parts pt on pt.id = jb.part_id
                        left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = c.city_tier
                       where jb.job_id = j.id),
           'visit_no', j.visit_no,
           'next_visit_end', j.next_visit_end,
           'extension', (select jsonb_build_object('id', e.id, 'status', e.status, 'slot_start', e.slot_start)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status in ('pending', 'declined')
                            and j.pro_id = auth.uid()
                          order by e.created_at desc limit 1),
           'handover', (select jsonb_build_object('done', e.done_note, 'left', e.left_note)
                          from public.job_extensions e
                         where e.case_id = c.id and e.status = 'approved'
                         order by e.created_at desc limit 1),
           'lead_name', lp.full_name,
           'can_ask', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null,
           'can_give', j.pro_id = auth.uid() and private.crew_of(auth.uid()) is not null and j.given_by is null,
           'sent_by', (select jsonb_build_object('crew_name', cr.name, 'giver_name', gp.full_name)
                         from public.crews cr, public.pros gp
                        where cr.id = j.crew_id and gp.id = j.given_by and j.pro_id = auth.uid()),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'pro_id', pp.id, 'name', pp.full_name, 'photo_path', pp.photo_path) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
           'requests', (select coalesce(jsonb_agg(jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'status', r.status, 'pro_id', rp.id, 'name', rp.full_name)
                          order by r.created_at), '[]'::jsonb)
                          from public.crew_job_requests r join public.pros rp on rp.id = r.to_pro
                         where r.job_id = j.id and r.from_pro = auth.uid() and j.pro_id = auth.uid()
                           and (r.status = 'pending' or (r.status = 'declined' and r.decided_at > now() - interval '1 day')))
         ) order by j.accepted_at), '[]'::jsonb)
    from public.jobs j
    join public.cases c on c.id = j.case_id
    join public.homes h on h.id = c.home_id
    join public.pros lp on lp.id = j.pro_id
    left join public.profiles pr on pr.id = c.customer_id
   where (j.pro_id = auth.uid()
          or exists (select 1 from public.job_partners jp
                      where jp.job_id = j.id and jp.pro_id = auth.uid() and jp.status = 'active'))
     and j.status in ('accepted', 'en_route', 'arrived', 'started');
$$;

-- ---------------------------------------------------------------------------
-- Customer live status: what the expert is bringing, while he is on his way.
-- ---------------------------------------------------------------------------
create or replace function public.booking_live_status(p_case_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_result jsonb;
  v_limit interval := make_interval(mins => (select value::int from private.settings where key = 'now_search_minutes'));
begin
  if not exists (select 1 from public.cases where id = p_case_id and customer_id = auth.uid()) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;

  select * into v_job from public.jobs
   where case_id = p_case_id
   order by (status = 'cancelled'), created_at desc
   limit 1;
  if not found then
    return null;
  end if;

  if v_job.status = 'requested' then
    perform private.match_job(v_job.id);
  end if;

  select jsonb_build_object(
           'job_id', j.id,
           'status', j.status,
           'search_started_at', j.search_started_at,
           'pros_alerted', (select count(*) from public.job_offers o where o.job_id = j.id),
           'accepted_at', j.accepted_at,
           'en_route_at', j.en_route_at,
           'arrived_at', j.arrived_at,
           'started_at', j.started_at,
           'work_done_at', j.work_done_at,
           'start_code', case when j.status in ('accepted', 'en_route', 'arrived') then j.start_code end,
           'pro', case when p.id is null then null else jsonb_build_object(
                    'name', p.full_name,
                    'level', p.level,
                    'jobs_done', (select count(*) from public.jobs d where d.pro_id = p.id and d.status in ('work_done', 'paid', 'closed')),
                    'photo_path', p.photo_path,
                    'verified', private.pro_is_verified(p.id),
                    'id', p.id,
                    'rating_avg', p.rating_avg,
                    'rating_count', p.rating_count
                  ) end,
           'crew', (select jsonb_build_object('name', cr.name, 'leader_name', lp.full_name)
                      from public.crews cr join public.pros lp on lp.id = cr.leader_id
                     where j.status <> 'requested'
                       and cr.id = coalesce(
                             j.crew_id,
                             (select jp.crew_id from public.job_partners jp
                               where jp.job_id = j.id and jp.status = 'active' and jp.crew_id is not null
                               order by jp.added_at limit 1))),
           'partners', (select coalesce(jsonb_agg(jsonb_build_object(
                          'name', pp.full_name,
                          'level', pp.level,
                          'photo_path', pp.photo_path,
                          'verified', private.pro_is_verified(pp.id)) order by jp.added_at), '[]'::jsonb)
                          from public.job_partners jp join public.pros pp on pp.id = jp.pro_id
                         where jp.job_id = j.id and jp.status = 'active'),
           'bringing', (select coalesce(jsonb_agg(jsonb_build_object(
                          'name_en', pt.name_en, 'name_hi', pt.name_hi, 'quantity', jb.quantity,
                          'price_paise', pr.price_paise) order by pt.sort_order), '[]'::jsonb)
                          from public.job_bring jb
                          join public.parts pt on pt.id = jb.part_id
                          left join public.part_rate_card pr on pr.part_id = pt.id and pr.city_tier = c.city_tier
                         where jb.job_id = j.id and j.status in ('accepted', 'en_route', 'arrived')),
           'visit_no', j.visit_no,
           'next_visit_start', j.next_visit_start,
           'next_visit_end', j.next_visit_end,
           'late', j.status = 'accepted' and j.next_visit_start is not null
                   and now() > j.next_visit_start + interval '30 minutes',
           'search_expired', j.status = 'requested' and c.requested_now and j.next_visit_start is null
                             and now() - j.search_started_at > v_limit
                             and not exists (select 1 from public.job_offers o where o.job_id = j.id and o.status = 'pending'),
           'extension', (select jsonb_build_object(
                           'id', e.id, 'reason', e.reason, 'done', e.done_note, 'left', e.left_note,
                           'slot_start', e.slot_start, 'slot_end', e.slot_end)
                           from public.job_extensions e
                          where e.job_id = j.id and e.for_visit = j.visit_no and e.status = 'pending'
                            and j.status = 'started')
         )
    into v_result
    from public.jobs j
    join public.cases c on c.id = j.case_id
    left join public.pros p on p.id = j.pro_id
   where j.id = v_job.id;
  return v_result;
end;
$$;
