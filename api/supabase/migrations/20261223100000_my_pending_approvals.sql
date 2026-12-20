-- my_pending_approvals(): which of MY bookings are waiting for MY approval of a material, and how many lines.
--
-- Why: the customer app shows a banner on Home and My Bookings. It must come from the live state of the material lines,
-- never from the notification inbox (a notification being read says nothing about whether the approval is done), and
-- it must not need one case_materials() call per booking.
--
-- "Waiting for the customer" is exactly approval_needed in private.mat_items_json (the booking's materials card):
--   a line the expert proposed that the customer has not decided      (status requested, proposed_at set), or
--   an extra line added after the approval that is not approved yet   (extra, approved_qty null, status requested or awaiting_shop).
-- On top of that only the customer's own bookings are read, and only while the request is open and the booking is live.
--
-- Returns [{ case_id, count, has_local }], newest proposal first, and nothing else: no product, price, expert or shop.
-- A caller who is not signed in gets []. Read-only.
create function public.my_pending_approvals()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('case_id', x.case_id, 'count', x.n, 'has_local', x.has_local)
                            order by x.since desc, x.case_id), '[]'::jsonb)
    from (select c.id as case_id,
                 count(*)::integer as n,
                 bool_or(i.source = 'local') as has_local,
                 max(coalesce(i.proposed_at, i.created_at)) as since
            from public.cases c
            join public.material_requests r on r.case_id = c.id and r.status = 'open'
            join public.material_request_items i on i.request_id = r.id
           where c.customer_id = auth.uid()
             and c.status not in ('cancelled', 'lost')
             and ((i.extra and i.approved_qty is null and i.status in ('requested', 'awaiting_shop'))
                  or (i.status = 'requested' and i.proposed_at is not null))
           group by c.id) x
$$;
revoke all on function public.my_pending_approvals() from public, anon;
grant execute on function public.my_pending_approvals() to authenticated;
