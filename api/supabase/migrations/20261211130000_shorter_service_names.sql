-- Shorter names for three services shown on the customer Home cards.
-- Only the display names change; codes, prices and past bookings are untouched.

update public.services set name_en = 'Flush not working', name_hi = 'फ़्लश खराब' where code = 'pl_flush_repair';
update public.services set name_en = 'TV wall installation' where code = 'el_tv_mount';
update public.services set name_en = 'Tap replacement', name_hi = 'नल बदलना' where code = 'pl_tap_install';
