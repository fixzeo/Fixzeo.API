-- Parts price list and service material list are staff-only tables (security review finding R2).
--
-- Until now every signed-in user could read part_rate_card (what Fixzeo pays for each part, per city
-- tier) and service_materials (which materials a service needs). No app reads either table directly:
-- customers, experts and shops get the prices that apply to their own booking through security-definer
-- functions (booking_live_status, material_estimate, pro_jobs, pro_quote_parts, pro_request_materials,
-- pro_suggested_materials, submit_quote), and Admin uses staff_service_materials. Those functions run
-- as the table owner, so they are not affected by this change.
drop policy "Signed-in users read part prices" on public.part_rate_card;
create policy "Staff read part prices" on public.part_rate_card
  for select to authenticated using ((select private.is_staff()));

drop policy "Signed-in users read service materials" on public.service_materials;
create policy "Staff read service materials" on public.service_materials
  for select to authenticated using ((select private.is_staff()));
