-- Fix: the "stay offline while an SOS is open" check ran with the pro's own rights, and row-level
-- security hides an SOS the customer raised from the pro, so the check found nothing and let the pro
-- go online. Run it with the owner's rights (it only reads, and only for the row being changed).
alter function private.pros_sos_offline() security definer;

-- Anyone who slipped through goes offline again.
update public.pros p
   set is_online = false
 where p.is_online
   and exists (
     select 1 from public.sos_events s join public.jobs j on j.id = s.job_id
      where j.pro_id = p.id and s.status <> 'resolved'
   );
