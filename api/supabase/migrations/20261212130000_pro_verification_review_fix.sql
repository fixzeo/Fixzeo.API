-- Fix: staff could not pass or fail an identity or selfie check. The previous version used
-- insert ... on conflict, and Postgres checks the new row's rules (identity needs its ID fields,
-- selfie needs a photo) before it finds the existing row. Update the row when it exists; insert
-- only for background and skill checks recorded without a submission.

create or replace function public.staff_review_check(
  p_pro uuid,
  p_check public.verification_check,
  p_status public.verification_status,
  p_note text default null,
  p_provider text default null,
  p_provider_ref text default null,
  p_valid_months integer default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note text := nullif(btrim(p_note), '');
  v_row public.pro_verifications;
  v_months integer := coalesce(p_valid_months, case when p_check = 'background' then 24 end);
begin
  if not private.is_staff() then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if not exists (select 1 from public.pros where id = p_pro) then
    raise exception using errcode = 'P0001', message = 'not_found';
  end if;
  if p_status not in ('passed', 'failed') then
    raise exception using errcode = 'P0001', message = 'invalid_status';
  end if;
  if p_status = 'failed' and (v_note is null or char_length(v_note) < 3) then
    raise exception using errcode = 'P0001', message = 'reason_required';
  end if;
  if char_length(v_note) > 500 then
    raise exception using errcode = 'P0001', message = 'note_too_long';
  end if;
  if v_months is not null and (v_months < 1 or v_months > 60) then
    raise exception using errcode = 'P0001', message = 'invalid_validity';
  end if;

  select * into v_row from public.pro_verifications where pro_id = p_pro and check_type = p_check for update;
  if p_check in ('identity', 'selfie') and not found then
    raise exception using errcode = 'P0001', message = 'nothing_submitted';
  end if;

  if found then
    update public.pro_verifications
       set status = p_status,
           provider = coalesce(nullif(btrim(p_provider), ''), provider),
           provider_ref = coalesce(nullif(btrim(p_provider_ref), ''), provider_ref),
           note = v_note,
           reviewed_at = now(),
           reviewed_by = auth.uid(),
           expires_at = case when p_status = 'passed' and v_months is not null then now() + make_interval(months => v_months) end
     where pro_id = p_pro and check_type = p_check;
  else
    insert into public.pro_verifications (pro_id, check_type, status, provider, provider_ref, note, submitted_at, reviewed_at, reviewed_by, expires_at)
    values (p_pro, p_check, p_status, nullif(btrim(p_provider), ''), nullif(btrim(p_provider_ref), ''), v_note, now(), now(), auth.uid(),
            case when p_status = 'passed' and v_months is not null then now() + make_interval(months => v_months) end);
  end if;

  if p_check = 'selfie' then
    update public.pros
       set photo_path = case when p_status = 'passed' then v_row.photo_path
                             when photo_path = v_row.photo_path then null
                             else photo_path end
     where id = p_pro;
  end if;

  insert into public.pro_verification_events (pro_id, check_type, status, note, changed_by)
  values (p_pro, p_check, p_status, v_note, auth.uid());
end;
$$;
