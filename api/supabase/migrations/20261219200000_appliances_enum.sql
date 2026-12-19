-- A new trade for home appliances (grinder, mixer, washing machine, fridge, AC, ...).
-- Its own file because a new enum value can only be used after this transaction has committed.
alter type public.trade add value if not exists 'appliances';
