-- Notifications: an in-app inbox for every signed-in user, a push outbox, and the triggers that fill them.
--
-- Design:
--   * One row per event per user in public.notifications. The apps read it (RLS: own rows) and Realtime sends
--     changes, so the app does not depend on polling alone. Text is built in the app from kind + params.
--   * private.notify() is the only writer. It de-duplicates on dedupe_key, so a retry or a second trigger
--     never produces a second row, and it queues a push for users who have a registered device.
--   * Push is sent by the edge function supabase/functions/send-push (Expo push service). It takes work with
--     push_claim() and reports with push_report(); both are for the service role only.
--   * Triggers on job_offers, material_request_items, workshop_orders and shops raise the events, so the
--     booking, procurement and workshop functions themselves are unchanged.
--
-- Kinds: job_offer, material_order (to shop members), material_update (to the expert, or the shop when the
-- expert cancels), repair_update (to workshop members and the expert), business_status (to shop members).

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null check (kind in ('job_offer', 'material_order', 'material_update', 'repair_update', 'business_status')),
  params jsonb not null default '{}'::jsonb,
  dedupe_key text not null,
  created_at timestamptz not null default now(),
  read_at timestamptz
);
create unique index notifications_dedupe_idx on public.notifications (dedupe_key);
create index notifications_user_idx on public.notifications (user_id, created_at desc);
create index notifications_unread_idx on public.notifications (user_id) where read_at is null;
revoke all on public.notifications from anon, authenticated;
grant select on public.notifications to authenticated;
alter table public.notifications enable row level security;
create policy "Users read their own notifications" on public.notifications for select to authenticated
  using (user_id = (select auth.uid()));

-- A phone (Expo push token) belonging to a user. Written only by register_push_token.
create table public.push_devices (
  token text primary key check (char_length(token) between 20 and 200),
  user_id uuid not null references public.profiles (id) on delete cascade,
  platform text not null check (platform in ('ios', 'android')),
  app text not null check (app in ('expert', 'customer')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  disabled_at timestamptz
);
create index push_devices_user_idx on public.push_devices (user_id) where disabled_at is null;
revoke all on public.push_devices from anon, authenticated;
alter table public.push_devices enable row level security;

create table public.push_outbox (
  id bigint generated always as identity primary key,
  notification_id uuid not null references public.notifications (id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'sending', 'sent', 'failed')),
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  sent_at timestamp with time zone
);
create index push_outbox_pending_idx on public.push_outbox (id) where status in ('pending', 'sending');
revoke all on public.push_outbox from anon, authenticated;
alter table public.push_outbox enable row level security;

-- The only writer. Returns quietly when the same event was already recorded.
create function private.notify(p_user uuid, p_kind text, p_params jsonb, p_dedupe text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if p_user is null then
    return;
  end if;
  insert into public.notifications (user_id, kind, params, dedupe_key)
  values (p_user, p_kind, coalesce(p_params, '{}'::jsonb), p_dedupe)
  on conflict (dedupe_key) do nothing
  returning id into v_id;
  if v_id is not null and exists (select 1 from public.push_devices d where d.user_id = p_user and d.disabled_at is null) then
    insert into public.push_outbox (notification_id) values (v_id);
  end if;
end;
$$;
revoke all on function private.notify(uuid, text, jsonb, text) from public, anon, authenticated;

-- Every active member of a shop (owner and staff).
create function private.notify_shop(p_shop uuid, p_kind text, p_params jsonb, p_dedupe text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
begin
  for r in select m.user_id from public.shop_members m where m.shop_id = p_shop and m.status = 'active' loop
    perform private.notify(r.user_id, p_kind, p_params, p_dedupe || ':' || r.user_id::text);
  end loop;
end;
$$;
revoke all on function private.notify_shop(uuid, text, jsonb, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------
-- An expert is offered a booking.
create function private.trg_notify_offer() returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_trade public.trade;
  v_now boolean;
begin
  select c.trade, c.requested_now into v_trade, v_now
    from public.jobs j join public.cases c on c.id = j.case_id where j.id = new.job_id;
  perform private.notify(new.pro_id, 'job_offer',
    jsonb_build_object('job_id', new.job_id, 'trade', v_trade, 'requested_now', coalesce(v_now, false), 'expires_at', new.expires_at),
    'offer:' || new.job_id::text || ':' || new.pro_id::text || ':' || new.round::text);
  return null;
end;
$$;
create trigger job_offers_notify after insert on public.job_offers
  for each row execute function private.trg_notify_offer();

-- Material items: a shop is asked (once per request, however many items), and the expert hears the answer.
create function private.trg_notify_material() returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_order public.procurement_orders;
  v_shop text;
  v_tx text := txid_current()::text;
  v_reason text := coalesce(nullif(current_setting('fixzeo.reason', true), ''), 'shop');
begin
  if new.status = old.status then
    return null;
  end if;
  select * into v_order from public.procurement_orders where id = coalesce(new.order_id, old.order_id);
  if not found then
    return null;
  end if;
  select name into v_shop from public.shops where id = v_order.shop_id;
  if new.status = 'awaiting_shop' then
    perform private.notify_shop(v_order.shop_id, 'material_order',
      jsonb_build_object('order_id', v_order.id, 'shop_id', v_order.shop_id, 'shop_name', v_shop),
      'mo:' || v_order.id::text || ':' || v_tx);
  elsif old.status = 'awaiting_shop' and new.status = 'reserved' then
    perform private.notify(v_order.pro_id, 'material_update',
      jsonb_build_object('order_id', v_order.id, 'shop_name', v_shop, 'result', 'confirmed'),
      'mu:' || v_order.id::text || ':confirmed:' || v_tx);
  elsif old.status = 'awaiting_shop' and new.status = 'requested' then
    perform private.notify(v_order.pro_id, 'material_update',
      jsonb_build_object('order_id', v_order.id, 'shop_name', v_shop, 'result', case when v_reason = 'timeout' then 'timeout' else 'declined' end),
      'mu:' || v_order.id::text || ':' || v_reason || ':' || v_tx);
  elsif old.status = 'reserved' and new.status = 'ready' then
    perform private.notify(v_order.pro_id, 'material_update',
      jsonb_build_object('order_id', v_order.id, 'shop_name', v_shop, 'result', 'ready'),
      'mu:' || v_order.id::text || ':ready:' || v_tx);
  elsif old.status = 'awaiting_shop' and new.status = 'cancelled' then
    perform private.notify_shop(v_order.shop_id, 'material_update',
      jsonb_build_object('order_id', v_order.id, 'shop_name', v_shop, 'result', 'cancelled'),
      'mu:' || v_order.id::text || ':cancelled:' || v_tx);
  end if;
  return null;
end;
$$;
create trigger material_items_notify after update of status on public.material_request_items
  for each row execute function private.trg_notify_material();

-- A repair order moves: the workshop's members and the expert are told (the customer app is out of scope here).
create function private.trg_notify_repair() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.status = old.status then
    return null;
  end if;
  if new.status = 'proposed' then
    return null;
  end if;
  perform private.notify_shop(new.shop_id, 'repair_update',
    jsonb_build_object('order_id', new.id, 'shop_id', new.shop_id, 'status', new.status),
    'ru:' || new.id::text || ':' || new.status);
  if new.status in ('approved', 'declined') then
    perform private.notify(new.pro_id, 'repair_update',
      jsonb_build_object('order_id', new.id, 'shop_id', new.shop_id, 'status', new.status),
      'rx:' || new.id::text || ':' || new.status);
  end if;
  return null;
end;
$$;
create trigger workshop_orders_notify after insert or update of status on public.workshop_orders
  for each row execute function private.trg_notify_repair();

-- Staff decide on a business: its members hear it.
create function private.trg_notify_business() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if new.status is distinct from old.status and new.status in ('active', 'rejected', 'paused') then
    perform private.notify_shop(new.id, 'business_status',
      jsonb_build_object('shop_id', new.id, 'name', new.name, 'status', new.status),
      'bs:' || new.id::text || ':' || new.status || ':' || txid_current()::text);
  end if;
  return null;
end;
$$;
create trigger shops_notify after update of status on public.shops
  for each row execute function private.trg_notify_business();

-- ---------------------------------------------------------------------------
-- What the apps call
-- ---------------------------------------------------------------------------
create function public.my_notifications(p_limit integer default 30, p_before timestamptz default null)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', n.id, 'kind', n.kind, 'params', n.params, 'created_at', n.created_at, 'read', n.read_at is not null)
         order by n.created_at desc, n.id), '[]'::jsonb)
    from (select * from public.notifications
           where user_id = auth.uid() and (p_before is null or created_at < p_before)
           order by created_at desc, id
           limit least(greatest(coalesce(p_limit, 30), 1), 100)) n
$$;

-- Counts for the badges. Volatile on purpose: it also lets expired shop requests go back to the expert, so
-- the apps' polls keep that moving without a background worker.
create function public.my_notification_counts()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform private.mat_expire();
  return jsonb_build_object(
    'unread', (select count(*) from public.notifications where user_id = v_uid and read_at is null),
    'offers', (select count(*) from public.job_offers o join public.jobs j on j.id = o.job_id
                where o.pro_id = v_uid and o.status = 'pending' and o.expires_at > now() and j.status = 'requested'),
    'shop_orders', coalesce((
       select jsonb_object_agg(x.shop_id, x.n) from (
         select o.shop_id, count(distinct o.id) as n
           from public.procurement_orders o
           join public.material_request_items i on i.order_id = o.id and i.status = 'awaiting_shop'
           join public.shop_members m on m.shop_id = o.shop_id and m.user_id = v_uid and m.status = 'active'
          group by o.shop_id) x), '{}'::jsonb),
    'shop_repairs', coalesce((
       select jsonb_object_agg(x.shop_id, x.n) from (
         select w.shop_id, count(*) as n
           from public.workshop_orders w
           join public.shop_members m on m.shop_id = w.shop_id and m.user_id = v_uid and m.status = 'active'
          where w.status in ('approved', 'picked_up', 'at_shop', 'diagnosed', 'repairing', 'ready')
          group by w.shop_id) x), '{}'::jsonb));
end;
$$;

-- Mark some (or, with no list, all) of my notifications read. Returns how many changed.
create function public.notifications_mark_read(p_ids uuid[] default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_n integer;
begin
  update public.notifications set read_at = now()
   where user_id = auth.uid() and read_at is null and (p_ids is null or id = any (p_ids));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Remember this phone for push. Errors: invalid_token.
create function public.register_push_token(p_token text, p_platform text, p_app text default 'expert')
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or p_token is null or p_token !~ '^(Expo|Exponent)PushToken\[[A-Za-z0-9_\-]{10,}\]$'
     or p_platform not in ('ios', 'android') or p_app not in ('expert', 'customer') then
    raise exception using errcode = 'P0001', message = 'invalid_token';
  end if;
  insert into public.push_devices (token, user_id, platform, app)
  values (p_token, auth.uid(), p_platform, p_app)
  on conflict (token) do update
     set user_id = excluded.user_id, platform = excluded.platform, app = excluded.app,
         disabled_at = null, updated_at = now();
end;
$$;

create function public.unregister_push_token(p_token text)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.push_devices set disabled_at = now() where token = p_token and user_id = auth.uid()
$$;

-- ---------------------------------------------------------------------------
-- For the send-push edge function (service role only)
-- ---------------------------------------------------------------------------
create function public.push_claim(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids bigint[];
begin
  -- 'sending' rows older than 5 minutes are taken again (the function died half-way).
  select array_agg(id) into v_ids from (
    select id from public.push_outbox
     where status = 'pending' or (status = 'sending' and created_at < now() - interval '5 minutes' and attempts < 5)
     order by id limit least(greatest(coalesce(p_limit, 50), 1), 200)
     for update skip locked) q;
  if v_ids is null then
    return '[]'::jsonb;
  end if;
  update public.push_outbox set status = 'sending', attempts = attempts + 1 where id = any (v_ids);
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', o.id, 'token', d.token, 'kind', n.kind, 'params', n.params,
                                        'notification_id', n.id))
      from public.push_outbox o
      join public.notifications n on n.id = o.notification_id
      join public.push_devices d on d.user_id = n.user_id and d.disabled_at is null
     where o.id = any (v_ids)), '[]'::jsonb);
end;
$$;

-- p_results: [{"id": <outbox id>, "ok": true|false, "error": "...", "dead_token": "..."}]
create function public.push_report(p_results jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
begin
  for r in select (e ->> 'id')::bigint as id, coalesce((e ->> 'ok')::boolean, false) as ok,
                  e ->> 'error' as error, e ->> 'dead_token' as dead_token
             from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) e loop
    update public.push_outbox
       set status = case when r.ok then 'sent' when attempts >= 5 then 'failed' else 'pending' end,
           last_error = left(r.error, 300), sent_at = case when r.ok then now() end
     where id = r.id;
    if r.dead_token is not null then
      update public.push_devices set disabled_at = now() where token = r.dead_token;
    end if;
  end loop;
end;
$$;

revoke all on function public.my_notifications(integer, timestamptz), public.my_notification_counts(),
  public.notifications_mark_read(uuid[]), public.register_push_token(text, text, text),
  public.unregister_push_token(text), public.push_claim(integer), public.push_report(jsonb) from public, anon, authenticated;
grant execute on function public.my_notifications(integer, timestamptz), public.my_notification_counts(),
  public.notifications_mark_read(uuid[]), public.register_push_token(text, text, text),
  public.unregister_push_token(text) to authenticated;
grant execute on function public.push_claim(integer), public.push_report(jsonb) to service_role;

-- Realtime: the apps listen for their own new notifications (RLS limits who sees which row).
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.notifications;
  end if;
end;
$$;
