-- Fix public catalog reads after applying the initial JHOXX.STORE schema.
-- Admins retain access to every product through "Admins manage products".
drop policy if exists "Public can read active products" on public.products;
create policy "Public can read active products" on public.products
for select to anon, authenticated using (active and available);
