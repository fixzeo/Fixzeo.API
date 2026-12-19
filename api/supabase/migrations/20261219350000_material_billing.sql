-- Slice 5 of the materials engine: materials reach the customer's bill, the customer approves extras and
-- price rises, and the shop's share is written to its ledger.
--
--   * The customer pays for what the expert USED: qty_consumed x the price fixed when the shop was chosen
--     (a lower price at hand-over wins). Unused parts go back to the shop and cost nothing.
--   * Approving an inspection quote (respond_quote) fixes the quantity and price of every listed material.
--     Anything added later, or a shop price above the tolerance, is an "extra" the customer must approve
--     (customer_decide_material) before the shop can reserve it.
--   * collect_cash adds the consumed materials to the bill as its own line (materials_paise). The money goes to
--     Fixzeo, which owes the shop: so it is NOT part of the expert's share, and a cash job's cash_to_settle includes it.
--     It refuses to bill while a material is still with the shop, with the expert or in dispute (materials_open).
--   * shop_ledger gets a 'sale' row per consumed item (and a 'commission' row when shop_commission_bps > 0).
--     Rows are append only and idempotent. Nothing is paid out here: staff create a settlement from the unsettled
--     rows and record the reference of a transfer made OUTSIDE Fixzeo. shop_settlement_frequency stays 'unset'.
-- Errors: not_found, invalid_step, materials_open. Money is in whole paise.

-- ---------------------------------------------------------------------------
-- The bill
-- ---------------------------------------------------------------------------
alter table public.job_payments
  add column materials_paise integer not null default 0 check (materials_paise >= 0);
alter table public.job_payments drop constraint job_payments_parts_add_up;
alter table public.job_payments
  add constraint job_payments_parts_add_up
  check (labour_paise + parts_paise + priority_paise + materials_paise = total_paise);

-- What the customer owes for materials so far: used quantity x the price fixed at hand-over.
create function private.mat_billable(p_case uuid) returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(round(i.qty_consumed * i.issue_price_paise)), 0)::bigint
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case and i.issue_price_paise is not null
$$;

-- Items that are not settled yet: still at the shop, with the expert, on the way back or in dispute.
create function private.mat_open_count(p_case uuid) returns integer
language sql stable security definer set search_path = ''
as $$
  select count(*)::integer
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
   where r.case_id = p_case
     and i.status in ('awaiting_shop', 'reserved', 'ready', 'issued', 'partially_consumed',
                      'return_requested', 'return_received', 'disputed')
$$;

-- Write what each shop is owed for a paid booking. Safe to run twice (idempotency keys).
create function private.mat_post_ledger(p_case uuid) returns void
language plpgsql security definer set search_path = ''
as $$
declare
  v_bps integer := (select value::integer from private.settings where key = 'shop_commission_bps');
begin
  insert into public.shop_ledger (shop_id, order_id, item_id, kind, amount_paise, idempotency_key, created_by)
  select o.shop_id, i.order_id, i.id, 'sale', round(i.qty_consumed * i.issue_price_paise)::bigint, 'sale:' || i.id, auth.uid()
    from public.material_request_items i
    join public.material_requests r on r.id = i.request_id
    join public.procurement_orders o on o.id = i.order_id
   where r.case_id = p_case and i.qty_consumed > 0 and i.issue_price_paise is not null
     and round(i.qty_consumed * i.issue_price_paise) <> 0
  on conflict (idempotency_key) do nothing;

  if v_bps > 0 then
    insert into public.shop_ledger (shop_id, order_id, item_id, kind, amount_paise, idempotency_key, created_by)
    select l.shop_id, l.order_id, l.item_id, 'commission', -round(l.amount_paise::numeric * v_bps / 10000)::bigint,
           'commission:' || l.item_id, auth.uid()
      from public.shop_ledger l
      join public.material_request_items i on i.id = l.item_id
      join public.material_requests r on r.id = i.request_id
     where r.case_id = p_case and l.kind = 'sale' and round(l.amount_paise::numeric * v_bps / 10000) <> 0
    on conflict (idempotency_key) do nothing;
  end if;
end;
$$;
revoke all on function private.mat_billable(uuid), private.mat_open_count(uuid), private.mat_post_ledger(uuid)
  from public, anon, authenticated;

-- Cash: the fee is added to the bill and goes 100% to the expert; consumed materials are added too and go to
-- Fixzeo (which owes the shop). Billing waits until every material is settled.
create or replace function public.collect_cash(p_job_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_job public.jobs;
  v_case public.cases;
  v_pay public.job_payments;
  v_total bigint;
  v_parts bigint;
  v_labour bigint;
  v_pro bigint;
  v_priority bigint;
  v_mat bigint;
begin
  select * into v_job from public.jobs where id = p_job_id and pro_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v_case from public.cases where id = v_job.case_id for update;

  if exists (select 1 from public.workshop_orders w where w.case_id = v_case.id
               and w.status not in ('delivered', 'cancelled', 'declined')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  select * into v_pay from public.job_payments where case_id = v_case.id;
  if not found then
    if v_job.status not in ('started', 'work_done')
       or (v_case.job_type = 'diagnose_and_fix' and v_case.status not in ('approved', 'completed', 'closed')) then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    v_total := coalesce(v_case.estimate_paise, 0);
    if v_total <= 0 then
      raise exception using errcode = 'P0001', message = 'invalid_step';
    end if;
    if private.mat_open_count(v_case.id) > 0 then
      raise exception using errcode = 'P0001', message = 'materials_open';
    end if;
    -- Materials never sent to a shop are dropped, and the list is closed for good.
    update public.material_request_items i set status = 'cancelled'
      from public.material_requests r where r.id = i.request_id and r.case_id = v_case.id and i.status = 'requested';
    update public.material_requests set status = 'closed', closed_at = now() where case_id = v_case.id and status = 'open';
    v_mat := private.mat_billable(v_case.id);
    -- Parts are billed only when the quote was approved (not for a declined quote or advice only).
    v_parts := case when v_case.status = 'closed' then 0 else least(v_case.parts_total_paise, v_total) end;
    v_labour := v_total - v_parts;
    v_priority := v_case.priority_paise;
    v_pro := private.pro_share_of_labour(v_labour) + v_parts + v_priority;
    v_total := v_total + v_priority + v_mat;
    insert into public.job_payments
      (case_id, job_id, customer_id, pro_id, method, status, total_paise, labour_paise, parts_paise,
       pro_paise, fixzeo_paise, gateway_paise, priority_paise, materials_paise, collected_at)
    values
      (v_case.id, v_job.id, v_case.customer_id, v_job.pro_id, 'cash', 'captured', v_total, v_labour, v_parts,
       v_pro, v_total - v_pro, 0, v_priority, v_mat, now())
    returning * into v_pay;
    perform private.mat_post_ledger(v_case.id);
  end if;

  return jsonb_build_object(
    'payment_id', v_pay.id, 'status', v_pay.status, 'method', v_pay.method,
    'total_paise', v_pay.total_paise, 'labour_paise', v_pay.labour_paise, 'parts_paise', v_pay.parts_paise,
    'pro_paise', v_pay.pro_paise, 'fixzeo_paise', v_pay.fixzeo_paise, 'priority_paise', v_pay.priority_paise,
    'materials_paise', v_pay.materials_paise);
end;
$$;

-- Expert: earnings. Unpaid jobs show what is billable now, including materials used so far.
create or replace function public.pro_earnings()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'week_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                             where p.pro_id = auth.uid() and p.status = 'captured'
                               and p.collected_at > now() - interval '7 days'), 0),
    'total_paise', coalesce((select sum(p.pro_paise) from public.job_payments p
                              where p.pro_id = auth.uid() and p.status = 'captured'), 0),
    'jobs_paid', (select count(*) from public.job_payments p where p.pro_id = auth.uid() and p.status = 'captured'),
    'cash_to_settle_paise', coalesce((select sum(p.fixzeo_paise) from public.job_payments p
                                       where p.pro_id = auth.uid() and p.status = 'captured'
                                         and p.method = 'cash' and p.settled_at is null), 0),
    'rating_avg', (select pr.rating_avg from public.pros pr where pr.id = auth.uid()),
    'rating_count', (select pr.rating_count from public.pros pr where pr.id = auth.uid()),
    'unpaid', (select coalesce(jsonb_agg(jsonb_build_object(
                  'job_id', j.id, 'title', c.title, 'trade', c.trade,
                  'total_paise', c.estimate_paise + c.priority_paise + private.mat_billable(c.id),
                  'done_at', j.work_done_at) order by j.work_done_at desc), '[]'::jsonb)
                 from public.jobs j join public.cases c on c.id = j.case_id
                where j.pro_id = auth.uid() and j.status = 'work_done' and coalesce(c.estimate_paise, 0) > 0
                  and not exists (select 1 from public.job_payments p where p.case_id = c.id)),
    'recent', (select coalesce(jsonb_agg(r.j order by r.at desc), '[]'::jsonb)
                 from (select jsonb_build_object(
                              'job_id', p.job_id, 'title', c.title, 'trade', c.trade, 'method', p.method,
                              'total_paise', p.total_paise, 'pro_paise', p.pro_paise,
                              'parts_paise', p.parts_paise, 'materials_paise', p.materials_paise,
                              'at', p.collected_at) as j,
                              p.collected_at as at
                         from public.job_payments p join public.cases c on c.id = p.case_id
                        where p.pro_id = auth.uid() and p.status = 'captured'
                        order by p.collected_at desc limit 20) r)
  );
$$;

-- ---------------------------------------------------------------------------
-- The quote and the customer's approvals
-- ---------------------------------------------------------------------------
-- Approving the quote fixes the quantity and price of the materials listed so far; declining it drops the ones
-- not yet handed over (anything already with the expert still has to come back).
create or replace function public.respond_quote(p_case_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_case public.cases;
  v_visit_fee bigint;
  r record;
begin
  select * into v_case from public.cases where id = p_case_id and customer_id = auth.uid() for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if v_case.status <> 'quoted' or p_approve is null then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;

  if p_approve then
    update public.cases
       set status = 'approved', estimate_paise = quote_total_paise, quote_decided_at = now()
     where id = p_case_id;
    update public.material_request_items i
       set approved_qty = i.qty_needed, approved_unit_price_paise = i.est_unit_price_paise, extra = false
      from public.material_requests q
     where q.id = i.request_id and q.case_id = p_case_id and i.approved_qty is null
       and i.status not in ('cancelled', 'consumed', 'return_verified');
    update public.material_requests set approved_at = now() where case_id = p_case_id and approved_at is null;
  else
    select coalesce(sum(unit_price_paise::bigint * quantity), 0) into v_visit_fee
      from public.case_items where case_id = p_case_id;
    update public.cases
       set status = 'closed', estimate_paise = v_visit_fee, quote_decided_at = now()
     where id = p_case_id;
    update public.jobs
       set status = 'work_done', work_done_at = now()
     where case_id = p_case_id and status = 'started';
    for r in
      select i.id, i.status from public.material_request_items i
        join public.material_requests q on q.id = i.request_id
       where q.case_id = p_case_id and i.status in ('requested', 'awaiting_shop', 'reserved', 'ready') for update of i
    loop
      if r.status = 'requested' then
        update public.material_request_items set status = 'cancelled' where id = r.id;
      else
        perform private.mat_release(r.id, 'cancelled');
      end if;
    end loop;
  end if;
end;
$$;

-- Customer: approve or decline a material that needs his approval (added after the quote, or whose price rose
-- above the tolerance). Approving fixes the quantity and the price shown.
create function public.customer_decide_material(p_item_id uuid, p_approve boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.material_request_items;
begin
  select i.* into v
    from public.material_request_items i
    join public.material_requests q on q.id = i.request_id
    join public.cases c on c.id = q.case_id
   where i.id = p_item_id and c.customer_id = auth.uid() for update of i;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_approve is null or not v.extra or v.approved_qty is not null or v.status not in ('requested', 'awaiting_shop') then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  if p_approve then
    update public.material_request_items
       set approved_qty = qty_needed, approved_unit_price_paise = est_unit_price_paise
     where id = p_item_id;
  elsif v.status = 'requested' then
    update public.material_request_items set status = 'cancelled' where id = p_item_id;
  else
    perform private.mat_release(p_item_id, 'cancelled');
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Ledger and settlements (records only: no money moves from here)
-- ---------------------------------------------------------------------------
-- A shop owner (or staff) sees what Fixzeo owes the shop, the latest entries and the settlements.
create function public.shop_ledger_summary(p_shop_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not (private.is_staff() or private.is_shop_member(p_shop_id, true)) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return jsonb_build_object(
    'unsettled_paise', coalesce((select sum(l.amount_paise) from public.shop_ledger l
                                  where l.shop_id = p_shop_id
                                    and not exists (select 1 from public.shop_settlement_lines sl where sl.ledger_id = l.id)), 0),
    'settled_paise', coalesce((select sum(s.amount_paise) from public.shop_settlements s
                                where s.shop_id = p_shop_id and s.status = 'paid'), 0),
    'frequency', (select value from private.settings where key = 'shop_settlement_frequency'),
    'entries', (select coalesce(jsonb_agg(e.j order by e.id desc), '[]'::jsonb)
                  from (select l.id, jsonb_build_object(
                                 'id', l.id, 'kind', l.kind, 'amount_paise', l.amount_paise, 'created_at', l.created_at,
                                 'item', p.name_en, 'settled', exists (select 1 from public.shop_settlement_lines sl where sl.ledger_id = l.id)) as j
                          from public.shop_ledger l
                          left join public.material_request_items i on i.id = l.item_id
                          left join public.parts p on p.id = i.part_id
                         where l.shop_id = p_shop_id order by l.id desc limit 50) e),
    'settlements', (select coalesce(jsonb_agg(jsonb_build_object(
                      'id', s.id, 'amount_paise', s.amount_paise, 'status', s.status, 'reference', s.reference,
                      'created_at', s.created_at, 'paid_at', s.paid_at) order by s.created_at desc), '[]'::jsonb)
                      from (select * from public.shop_settlements where shop_id = p_shop_id
                             order by created_at desc limit 20) s));
end;
$$;

-- Staff: every shop that is owed something or has a settlement in progress, and whether its payout details are
-- on file.
create function public.staff_shop_balances()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  return jsonb_build_object(
    'frequency', (select value from private.settings where key = 'shop_settlement_frequency'),
    'shops', (select coalesce(jsonb_agg(b.j order by b.owed desc, b.name), '[]'::jsonb)
                from (select s.name, coalesce(u.owed, 0) as owed, jsonb_build_object(
                               'shop_id', s.id, 'name', s.name, 'unsettled_paise', coalesce(u.owed, 0),
                               'open_settlement', (select jsonb_build_object('id', x.id, 'amount_paise', x.amount_paise, 'status', x.status)
                                                     from public.shop_settlements x
                                                    where x.shop_id = s.id and x.status in ('pending', 'processing') limit 1),
                               'payout_on_file', (s.payout_upi is not null or s.payout_account_last4 is not null)) as j
                        from public.shops s
                        left join (select l.shop_id, sum(l.amount_paise) as owed from public.shop_ledger l
                                    where not exists (select 1 from public.shop_settlement_lines sl where sl.ledger_id = l.id)
                                    group by l.shop_id) u on u.shop_id = s.id
                       where coalesce(u.owed, 0) <> 0
                          or exists (select 1 from public.shop_settlements x where x.shop_id = s.id and x.status in ('pending', 'processing'))) b));
end;
$$;

-- Staff: gather every unsettled ledger row of a shop into one settlement (pending). Nothing is paid.
create function public.staff_create_settlement(p_shop_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_sum bigint;
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  perform 1 from public.shops where id = p_shop_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select coalesce(sum(l.amount_paise), 0) into v_sum from public.shop_ledger l
   where l.shop_id = p_shop_id and not exists (select 1 from public.shop_settlement_lines sl where sl.ledger_id = l.id);
  if v_sum <= 0 or exists (select 1 from public.shop_settlements where shop_id = p_shop_id and status in ('pending', 'processing')) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  insert into public.shop_settlements (shop_id, amount_paise, created_by) values (p_shop_id, v_sum, auth.uid())
  returning id into v_id;
  insert into public.shop_settlement_lines (settlement_id, ledger_id)
  select v_id, l.id from public.shop_ledger l
   where l.shop_id = p_shop_id and not exists (select 1 from public.shop_settlement_lines sl where sl.ledger_id = l.id);
  return v_id;
end;
$$;

-- Staff: move a settlement along. 'paid' needs the reference of a transfer made outside Fixzeo.
-- 'failed' and 'cancelled' give the ledger rows back so they go into the next settlement.
create function public.staff_update_settlement(p_settlement_id uuid, p_status text, p_reference text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v public.shop_settlements;
  v_ref text := nullif(btrim(p_reference), '');
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  select * into v from public.shop_settlements where id = p_settlement_id for update;
  if not found then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not ((v.status = 'pending' and p_status in ('processing', 'paid', 'cancelled'))
       or (v.status = 'processing' and p_status in ('paid', 'failed', 'cancelled')))
     or (p_status = 'paid' and (v_ref is null or char_length(v_ref) > 120)) then
    raise exception using errcode = 'P0001', message = 'invalid_step';
  end if;
  update public.shop_settlements
     set status = p_status,
         reference = coalesce(v_ref, reference),
         paid_at = case when p_status = 'paid' then now() end
   where id = p_settlement_id;
  if p_status in ('failed', 'cancelled') then
    delete from public.shop_settlement_lines where settlement_id = p_settlement_id;
  end if;
end;
$$;

revoke all on function public.customer_decide_material(uuid, boolean), public.shop_ledger_summary(uuid),
  public.staff_shop_balances(), public.staff_create_settlement(uuid), public.staff_update_settlement(uuid, text, text)
  from public, anon;
grant execute on function public.customer_decide_material(uuid, boolean), public.shop_ledger_summary(uuid),
  public.staff_shop_balances(), public.staff_create_settlement(uuid), public.staff_update_settlement(uuid, text, text)
  to authenticated;
