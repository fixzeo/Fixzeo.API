-- WorkLife catalogue, part 1 of 2: new enum values.
-- Kept in its own migration because a new enum value cannot be used in the transaction that adds it.
--   furniture_assembly: the fourth trade of the catalogue (assembling new boxed furniture at home).
--   after_inspection:   a fixed-price job the expert picks after an inspection visit. Customers never
--                       book these directly (book_case() rejects them); the app lists them with their prices.

alter type public.trade add value if not exists 'furniture_assembly';
alter type public.job_type add value if not exists 'after_inspection';
