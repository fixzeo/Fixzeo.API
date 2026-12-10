-- "Most booked services" on the customer Home screen.
--
-- most_booked_services returns the active services booked most often in the last p_days days
-- (cancelled and lost bookings do not count), most booked first. It returns only service ids, never
-- counts or anything about the bookings themselves, so it is safe for every signed-in user.
-- The app shows a hand-picked list instead while fewer than 4 services have been booked.

create function public.most_booked_services(p_days integer default 30, p_limit integer default 8)
returns table (service_id uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select ci.service_id
    from public.case_items ci
    join public.cases c on c.id = ci.case_id
    join public.services s on s.id = ci.service_id
   where s.is_active
     and c.status not in ('cancelled', 'lost')
     and ci.created_at >= now() - make_interval(days => least(greatest(coalesce(p_days, 30), 1), 90))
   group by ci.service_id
   order by count(distinct ci.case_id) desc, min(s.sort_order), ci.service_id
   limit least(greatest(coalesce(p_limit, 8), 1), 20);
$$;

comment on function public.most_booked_services(integer, integer) is
  'Ids of the active services booked most in the last p_days days (1-90), most booked first. No counts.';

revoke all on function public.most_booked_services(integer, integer) from public, anon;
grant execute on function public.most_booked_services(integer, integer) to authenticated;
