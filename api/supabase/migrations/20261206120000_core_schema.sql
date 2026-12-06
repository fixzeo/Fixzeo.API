-- Fixzeo core schema v1: people, service catalogue, homes, pro applications and cases.
-- Matching, jobs, payments and payouts come in later migrations.
--
-- Access model
--   * Every table has Row Level Security on.
--   * Privileges are granted per column, so users can only write the columns listed here.
--     Status, level, prices and anything else that decides money or trust are written only by
--     server code (Edge Functions with the service role, or security-definer functions).
--   * Staff roles come from auth.jwt() -> app_metadata -> roles (set by the server, never by users).
--   * Enums must match packages/shared/src/DomainConstants.ts.

create extension if not exists postgis with schema extensions;

-- ---------------------------------------------------------------------------
-- Helpers (private schema: not exposed through the API)
-- ---------------------------------------------------------------------------
create schema if not exists private;
grant usage on schema private to anon, authenticated, service_role;

create function private.has_role(role_name text)
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce((auth.jwt() -> 'app_metadata' -> 'roles') ? role_name, false);
$$;

create function private.is_staff()
returns boolean
language sql
stable
set search_path = ''
as $$
  select private.has_role('ops') or private.has_role('admin');
$$;

create function private.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------------
create type public.trade as enum ('plumbing', 'electrical', 'carpentry', 'waterproofing', 'cleaning');
create type public.job_type as enum ('quick_fix', 'diagnose_and_fix', 'project', 'business_contract');
create type public.case_status as enum (
  'new', 'triaged', 'inspection_booked', 'inspected', 'quoted', 'approved',
  'scheduled', 'in_progress', 'completed', 'closed', 'cancelled', 'lost'
);
create type public.job_status as enum (
  'requested', 'matched', 'accepted', 'en_route', 'arrived', 'started',
  'work_done', 'paid', 'closed', 'cancelled'
);
create type public.payment_status as enum ('created', 'captured', 'held', 'released', 'refunded', 'disputed');
create type public.pro_status as enum ('applied', 'verifying', 'training', 'active', 'paused', 'suspended', 'rejected');
create type public.app_language as enum ('en', 'hi');

-- ---------------------------------------------------------------------------
-- Profiles: one per auth user (customers and pros alike)
-- ---------------------------------------------------------------------------
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  phone text unique check (phone ~ '^\+91[6-9][0-9]{9}$'),
  full_name text check (char_length(full_name) between 1 and 80),
  preferred_language public.app_language not null default 'en',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
comment on table public.profiles is 'One row per signed-up person. Created automatically when an auth user is created.';

create trigger profiles_updated_at before update on public.profiles
  for each row execute function private.set_updated_at();

-- Create the profile when Supabase Auth creates the user. Auth stores phones without "+".
create function private.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, phone)
  values (
    new.id,
    case when new.phone ~ '^91[6-9][0-9]{9}$' then '+' || new.phone end
  );
  return new;
end;
$$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function private.handle_new_user();

-- ---------------------------------------------------------------------------
-- Zones: the areas Fixzeo serves (launch: one zone)
-- ---------------------------------------------------------------------------
create table public.zones (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9-]{2,40}$'),
  name text not null,
  city text not null,
  city_tier smallint not null check (city_tier between 1 and 3),
  boundary extensions.geography (multipolygon, 4326),
  is_active boolean not null default false,
  created_at timestamptz not null default now()
);
create index zones_boundary_idx on public.zones using gist (boundary);

-- ---------------------------------------------------------------------------
-- Service catalogue and rate card (labour only, integer paise)
-- ---------------------------------------------------------------------------
create table public.services (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9_]{2,60}$'),
  trade public.trade not null,
  job_type public.job_type not null,
  name_en text not null,
  name_hi text not null,
  unit_en text,
  unit_hi text,
  sort_order integer not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create index services_trade_idx on public.services (trade, sort_order);

-- Price per city tier (1 = metro, 2 = tier-2, 3 = tier-3). Plan sections 8.1 and 8.2.
create table public.rate_card (
  service_id uuid not null references public.services (id) on delete cascade,
  city_tier smallint not null check (city_tier between 1 and 3),
  price_paise integer not null check (price_paise >= 0),
  updated_at timestamptz not null default now(),
  primary key (service_id, city_tier)
);

create trigger rate_card_updated_at before update on public.rate_card
  for each row execute function private.set_updated_at();

-- ---------------------------------------------------------------------------
-- Homes: a customer's addresses. Basis of the Home Record.
-- ---------------------------------------------------------------------------
create table public.homes (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  label text not null default 'Home' check (char_length(label) between 1 and 40),
  address_line text not null check (char_length(address_line) between 5 and 300),
  landmark text check (char_length(landmark) <= 120),
  pincode text not null check (pincode ~ '^[1-9][0-9]{5}$'),
  location extensions.geography (point, 4326),
  zone_id uuid references public.zones (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index homes_owner_idx on public.homes (owner_id);
create index homes_location_idx on public.homes using gist (location);

create trigger homes_updated_at before update on public.homes
  for each row execute function private.set_updated_at();

-- ---------------------------------------------------------------------------
-- Pros: application and working state of a service professional
-- ---------------------------------------------------------------------------
create table public.pros (
  id uuid primary key default auth.uid() references public.profiles (id) on delete cascade,
  full_name text not null check (char_length(full_name) between 2 and 80),
  trades public.trade[] not null check (cardinality(trades) between 1 and 5),
  home_zone_id uuid references public.zones (id),
  status public.pro_status not null default 'applied',
  level smallint not null default 1 check (level between 1 and 4),
  is_online boolean not null default false,
  last_location extensions.geography (point, 4326),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- Only active pros can be online.
  constraint pros_online_only_when_active check (not is_online or status = 'active')
);
create index pros_status_idx on public.pros (status);
create index pros_location_idx on public.pros using gist (last_location);

create trigger pros_updated_at before update on public.pros
  for each row execute function private.set_updated_at();

-- ---------------------------------------------------------------------------
-- Cases: one home problem, owned by a Fixzeo case manager. Jobs hang off cases later.
-- ---------------------------------------------------------------------------
create table public.cases (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null default auth.uid() references public.profiles (id) on delete restrict,
  home_id uuid not null references public.homes (id) on delete restrict,
  trade public.trade not null,
  job_type public.job_type not null,
  status public.case_status not null default 'new',
  title text not null check (char_length(title) between 3 and 120),
  description text check (char_length(description) <= 2000),
  case_manager_id uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index cases_customer_idx on public.cases (customer_id, created_at desc);
create index cases_status_idx on public.cases (status);

create trigger cases_updated_at before update on public.cases
  for each row execute function private.set_updated_at();

-- ---------------------------------------------------------------------------
-- Privileges. Start from nothing, then grant exactly what each role needs.
-- ---------------------------------------------------------------------------
revoke all on public.profiles, public.zones, public.services, public.rate_card,
  public.homes, public.pros, public.cases from anon, authenticated;

-- Catalogue: anyone may read (prices are shown before login).
grant select on public.zones, public.services, public.rate_card to anon, authenticated;

-- Profiles: read; change only your name and language.
grant select on public.profiles to authenticated;
grant update (full_name, preferred_language) on public.profiles to authenticated;

-- Homes: full control of your own, except who owns them.
grant select, delete on public.homes to authenticated;
-- Apps may choose the id (a random UUID) so an action queued offline can be retried without duplicates.
grant insert (id, label, address_line, landmark, pincode, location, zone_id) on public.homes to authenticated;
grant update (label, address_line, landmark, pincode, location, zone_id) on public.homes to authenticated;

-- Pros: apply, read your own record, go online/offline. Status and level are server-only.
grant select on public.pros to authenticated;
grant insert (full_name, trades, home_zone_id) on public.pros to authenticated;
grant update (is_online, last_location) on public.pros to authenticated;

-- Cases: open and read your own. Status and case manager are server-only.
grant select on public.cases to authenticated;
grant insert (id, home_id, trade, job_type, title, description) on public.cases to authenticated;

-- ---------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.zones enable row level security;
alter table public.services enable row level security;
alter table public.rate_card enable row level security;
alter table public.homes enable row level security;
alter table public.pros enable row level security;
alter table public.cases enable row level security;

-- Catalogue
create policy "Active zones are public" on public.zones
  for select to anon, authenticated using (is_active or (select private.is_staff()));
create policy "Active services are public" on public.services
  for select to anon, authenticated using (is_active or (select private.is_staff()));
create policy "Prices of active services are public" on public.rate_card
  for select to anon, authenticated
  using (exists (select 1 from public.services s where s.id = service_id and (s.is_active or (select private.is_staff()))));

-- Profiles
create policy "Read own profile; staff read all" on public.profiles
  for select to authenticated using (id = (select auth.uid()) or (select private.is_staff()));
create policy "Update own profile" on public.profiles
  for update to authenticated using (id = (select auth.uid())) with check (id = (select auth.uid()));

-- Homes
create policy "Read own homes; staff read all" on public.homes
  for select to authenticated using (owner_id = (select auth.uid()) or (select private.is_staff()));
create policy "Add own homes" on public.homes
  for insert to authenticated with check (owner_id = (select auth.uid()));
create policy "Update own homes" on public.homes
  for update to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));
create policy "Delete own homes" on public.homes
  for delete to authenticated using (owner_id = (select auth.uid()));

-- Pros
create policy "Read own pro record; staff read all" on public.pros
  for select to authenticated using (id = (select auth.uid()) or (select private.is_staff()));
create policy "Apply as a pro for yourself" on public.pros
  for insert to authenticated with check (id = (select auth.uid()) and status = 'applied' and level = 1);
create policy "Active pros set own online state" on public.pros
  for update to authenticated
  using (id = (select auth.uid()) and status = 'active')
  with check (id = (select auth.uid()) and status = 'active');

-- Cases
create policy "Read own cases; staff read all" on public.cases
  for select to authenticated using (customer_id = (select auth.uid()) or (select private.is_staff()));
create policy "Open a case for your own home" on public.cases
  for insert to authenticated
  with check (
    customer_id = (select auth.uid())
    and status = 'new'
    and job_type in ('quick_fix', 'diagnose_and_fix')
    and exists (select 1 from public.homes h where h.id = home_id and h.owner_id = (select auth.uid()))
  );
