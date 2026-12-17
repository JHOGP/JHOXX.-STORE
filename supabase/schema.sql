-- JHOXX.STORE initial Supabase schema.
-- Run in the Supabase SQL Editor. Never put a service_role key in the site.
begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.store_settings (
  id smallint primary key default 1 check (id = 1),
  maintenance_enabled boolean not null default false,
  maintenance_message text not null default 'Estamos realizando mejoras. Vuelve pronto.',
  pending_order_limit integer not null default 50 check (pending_order_limit > 0),
  support_whatsapp text not null default '51979985875',
  yape_phone text,
  yape_qr_path text,
  updated_at timestamptz not null default now()
);

insert into public.store_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.products (
  id text primary key,
  name text not null,
  category text not null check (category in ('Diamantes', 'Pases', 'Fragmentos universales')),
  diamonds integer,
  fixed_price numeric(10,2),
  economic_price numeric(10,2),
  unlimited_price numeric(10,2),
  cost_price numeric(10,2),
  image_url text,
  active boolean not null default true,
  available boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (
    (category = 'Diamantes' and diamonds > 0 and fixed_price is null
      and economic_price >= 0 and unlimited_price >= 0)
    or
    (category <> 'Diamantes' and fixed_price >= 0
      and economic_price is null and unlimited_price is null)
  )
);

insert into public.products
  (id, name, category, diamonds, economic_price, unlimited_price)
values
  ('diamonds-110', '110 diamantes', 'Diamantes', 110, 2.90, 3.30),
  ('diamonds-341', '341 diamantes', 'Diamantes', 341, 8.00, 9.50),
  ('diamonds-572', '572 diamantes', 'Diamantes', 572, 13.00, 15.50),
  ('diamonds-1166', '1,166 diamantes', 'Diamantes', 1166, 24.00, 28.50),
  ('diamonds-2400', '2,400 diamantes', 'Diamantes', 2400, 44.00, 54.00),
  ('diamonds-6160', '6,160 diamantes', 'Diamantes', 6160, 99.00, 129.00)
on conflict (id) do update set
  name = excluded.name,
  category = excluded.category,
  diamonds = excluded.diamonds,
  economic_price = excluded.economic_price,
  unlimited_price = excluded.unlimited_price,
  updated_at = now();

insert into public.products (id, name, category, fixed_price)
values
  ('pass', 'Pase', 'Pases', 5.00),
  ('fragments-300', '300 fragmentos', 'Fragmentos universales', 35.00),
  ('fragments-500', '500 fragmentos', 'Fragmentos universales', 50.00),
  ('fragments-800', '800 fragmentos', 'Fragmentos universales', 75.00),
  ('fragments-900', '900 fragmentos', 'Fragmentos universales', 85.00),
  ('fragments-1100', '1,100 fragmentos', 'Fragmentos universales', 105.00),
  ('fragments-1200', '1,200 fragmentos', 'Fragmentos universales', 120.00),
  ('fragments-1450', '1,450 fragmentos', 'Fragmentos universales', 135.00)
on conflict (id) do update set
  name = excluded.name,
  category = excluded.category,
  fixed_price = excluded.fixed_price,
  updated_at = now();

create table if not exists public.store_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_number text not null unique default
    ('JHX-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10))),
  customer_name text not null,
  player_id text not null check (player_id ~ '^[0-9]{5,30}$'),
  product_id text not null references public.products(id),
  product_name text not null,
  category text not null,
  diamond_method text check (diamond_method in ('economic', 'unlimited')),
  unit_price numeric(10,2) not null check (unit_price >= 0),
  payment_method text not null default 'Yape' check (payment_method = 'Yape'),
  status text not null default 'payment_pending'
    check (status in (
      'payment_pending', 'payment_confirmed', 'recharge_in_progress',
      'completed', 'rejected', 'refunded'
    )),
  access_token_hash bytea not null,
  transaction_number text,
  receipt_path text,
  completion_proof_path text,
  rejection_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  payment_confirmed_at timestamptz,
  completed_at timestamptz,
  constraint diamond_method_matches_category check (
    (category = 'Diamantes' and diamond_method is not null)
    or (category <> 'Diamantes' and diamond_method is null)
  )
);

create unique index if not exists orders_transaction_number_unique
  on public.orders (lower(btrim(transaction_number)))
  where transaction_number is not null and btrim(transaction_number) <> '';

create table if not exists public.order_activity (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders(id) on delete cascade,
  actor_user_id uuid references auth.users(id),
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.refunds (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders(id),
  amount numeric(10,2) not null check (amount > 0),
  reason text not null,
  status text not null default 'recorded'
    check (status in ('recorded', 'processed', 'cancelled')),
  recorded_by uuid not null references auth.users(id),
  created_at timestamptz not null default now()
);

create table if not exists public.admin_notifications (
  id bigint generated always as identity primary key,
  order_id uuid references public.orders(id) on delete cascade,
  event text not null,
  reviewed_at timestamptz,
  created_at timestamptz not null default now()
);

create or replace function public.is_store_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.store_admins where user_id = (select auth.uid())
  );
$$;

revoke all on function public.is_store_admin() from public;
grant execute on function public.is_store_admin() to authenticated;

create or replace function public.create_store_order(
  p_customer_name text,
  p_player_id text,
  p_confirm_player_id text,
  p_product_id text,
  p_diamond_method text,
  p_access_token text
)
returns table (order_number text, access_token text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_product public.products%rowtype;
  v_settings public.store_settings%rowtype;
  v_price numeric(10,2);
  v_order_number text;
  v_pending_count integer;
begin
  if length(btrim(coalesce(p_customer_name, ''))) not between 1 and 80 then
    raise exception 'Ingresa un nombre válido.';
  end if;
  if p_player_id !~ '^[0-9]{5,30}$'
     or p_player_id <> p_confirm_player_id then
    raise exception 'El ID de Free Fire no coincide con su confirmación.';
  end if;
  if p_access_token !~ '^[A-Za-z0-9_-]{32,128}$' then
    raise exception 'Token de seguimiento inválido.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('jhoxx-pending-orders'));
  select * into v_settings from public.store_settings where id = 1;
  if v_settings.maintenance_enabled then
    raise exception 'La tienda está temporalmente en mantenimiento.';
  end if;

  select count(*) into v_pending_count
  from public.orders
  where status in ('payment_pending', 'payment_confirmed', 'recharge_in_progress');
  if v_pending_count >= v_settings.pending_order_limit then
    raise exception 'La tienda alcanzó temporalmente el límite de pedidos pendientes.';
  end if;

  select * into v_product
  from public.products
  where id = p_product_id and active and available;
  if not found then
    raise exception 'Producto no disponible.';
  end if;

  if v_product.category = 'Diamantes' then
    if p_diamond_method not in ('economic', 'unlimited') then
      raise exception 'Selecciona un método de recarga.';
    end if;
    v_price := case p_diamond_method
      when 'economic' then v_product.economic_price
      when 'unlimited' then v_product.unlimited_price
    end;
  else
    if p_diamond_method is not null then
      raise exception 'Método de recarga inesperado.';
    end if;
    v_price := v_product.fixed_price;
  end if;

  insert into public.orders (
    customer_name, player_id, product_id, product_name, category,
    diamond_method, unit_price, access_token_hash
  ) values (
    btrim(p_customer_name), p_player_id, v_product.id, v_product.name,
    v_product.category, p_diamond_method, v_price,
    extensions.digest(p_access_token, 'sha256')
  ) returning orders.order_number into v_order_number;

  return query select v_order_number, p_access_token;
end;
$$;

create or replace function public.can_upload_order_receipt(p_object_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.orders o
    where o.order_number = split_part(p_object_name, '/', 1)
      and o.access_token_hash =
        extensions.digest(split_part(p_object_name, '/', 2), 'sha256')
      and o.status = 'payment_pending'
      and o.receipt_path is null
      and split_part(p_object_name, '/', 3) <> ''
      and split_part(p_object_name, '/', 4) = ''
  );
$$;

create or replace function public.attach_order_receipt(
  p_order_number text,
  p_access_token text,
  p_object_path text,
  p_transaction_number text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
begin
  select * into v_order
  from public.orders
  where order_number = p_order_number
    and access_token_hash = extensions.digest(p_access_token, 'sha256')
  for update;
  if not found or v_order.status <> 'payment_pending' then
    raise exception 'Pedido no encontrado o ya no admite comprobantes.';
  end if;
  if split_part(p_object_path, '/', 1) <> p_order_number
     or split_part(p_object_path, '/', 2) <> p_access_token
     or split_part(p_object_path, '/', 3) = ''
     or split_part(p_object_path, '/', 4) <> '' then
    raise exception 'Ruta de comprobante inválida.';
  end if;
  if p_transaction_number is not null and
     length(btrim(p_transaction_number)) not between 1 and 80 then
    raise exception 'Número de operación inválido.';
  end if;
  update public.orders
  set receipt_path = p_object_path,
      transaction_number = nullif(btrim(p_transaction_number), ''),
      updated_at = now()
  where id = v_order.id;
  insert into public.order_activity (order_id, action)
  values (v_order.id, 'receipt_submitted');
end;
$$;

create or replace function public.get_public_order_status(
  p_order_number text,
  p_access_token text
)
returns table (
  order_number text,
  status text,
  created_at timestamptz,
  updated_at timestamptz,
  rejection_reason text
)
language sql
stable
security definer
set search_path = ''
as $$
  select o.order_number, o.status, o.created_at, o.updated_at, o.rejection_reason
  from public.orders o
  where o.order_number = p_order_number
    and o.access_token_hash = extensions.digest(p_access_token, 'sha256');
$$;

create or replace function public.admin_set_payment_status(
  p_order_number text,
  p_approved boolean,
  p_rejection_reason text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
  v_new_status text;
begin
  if not public.is_store_admin() then raise exception 'No autorizado.'; end if;
  v_new_status := case when p_approved then 'payment_confirmed' else 'rejected' end;
  if not p_approved and length(btrim(coalesce(p_rejection_reason, ''))) = 0 then
    raise exception 'Indica el motivo del rechazo.';
  end if;
  update public.orders
  set status = v_new_status,
      payment_confirmed_at = case when p_approved then now() else null end,
      rejection_reason = case when p_approved then null else btrim(p_rejection_reason) end,
      updated_at = now()
  where order_number = p_order_number and status = 'payment_pending'
  returning * into v_order;
  if not found then raise exception 'Pedido no encontrado o ya procesado.'; end if;
  insert into public.order_activity (order_id, actor_user_id, action, details)
  values (v_order.id, auth.uid(), v_new_status,
    jsonb_build_object('reason', v_order.rejection_reason));
end;
$$;

create or replace function public.admin_start_recharge(p_order_number text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
begin
  if not public.is_store_admin() then raise exception 'No autorizado.'; end if;
  update public.orders set status = 'recharge_in_progress', updated_at = now()
  where order_number = p_order_number and status = 'payment_confirmed'
  returning * into v_order;
  if not found then raise exception 'Pedido no encontrado o no está pagado.'; end if;
  insert into public.order_activity (order_id, actor_user_id, action)
  values (v_order.id, auth.uid(), 'recharge_started');
end;
$$;

create or replace function public.admin_complete_recharge(
  p_order_number text,
  p_completion_proof_path text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
begin
  if not public.is_store_admin() then raise exception 'No autorizado.'; end if;
  update public.orders
  set status = 'completed', completed_at = now(),
      completion_proof_path = p_completion_proof_path, updated_at = now()
  where order_number = p_order_number
    and status in ('payment_confirmed', 'recharge_in_progress')
  returning * into v_order;
  if not found then raise exception 'Pedido no encontrado o no está listo.'; end if;
  insert into public.order_activity (order_id, actor_user_id, action)
  values (v_order.id, auth.uid(), 'recharge_completed');
end;
$$;

create or replace function public.admin_record_refund(
  p_order_number text,
  p_amount numeric,
  p_reason text,
  p_status text default 'recorded'
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders%rowtype;
begin
  if not public.is_store_admin() then raise exception 'No autorizado.'; end if;
  if p_status not in ('recorded', 'processed', 'cancelled')
     or length(btrim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Datos de reembolso inválidos.';
  end if;
  select * into v_order from public.orders where order_number = p_order_number;
  if not found then raise exception 'Pedido no encontrado.'; end if;
  insert into public.refunds (order_id, amount, reason, status, recorded_by)
  values (v_order.id, p_amount, btrim(p_reason), p_status, auth.uid());
  if p_status = 'processed' then
    update public.orders set status = 'refunded', updated_at = now()
    where id = v_order.id;
  end if;
  insert into public.order_activity (order_id, actor_user_id, action, details)
  values (v_order.id, auth.uid(), 'refund_' || p_status,
    jsonb_build_object('amount', p_amount, 'reason', btrim(p_reason)));
end;
$$;

create or replace function public.create_admin_notification()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into public.admin_notifications (order_id, event)
    values (new.id, 'new_order');
  elsif new.status is distinct from old.status then
    insert into public.admin_notifications (order_id, event)
    values (new.id, new.status);
  elsif new.receipt_path is distinct from old.receipt_path
        and new.receipt_path is not null then
    insert into public.admin_notifications (order_id, event)
    values (new.id, 'receipt_submitted');
  end if;
  return new;
end;
$$;

drop trigger if exists orders_admin_notifications on public.orders;
create trigger orders_admin_notifications
after insert or update on public.orders
for each row execute function public.create_admin_notification();

alter table public.store_settings enable row level security;
alter table public.products enable row level security;
alter table public.store_admins enable row level security;
alter table public.orders enable row level security;
alter table public.order_activity enable row level security;
alter table public.refunds enable row level security;
alter table public.admin_notifications enable row level security;

drop policy if exists "Public can read store settings" on public.store_settings;
create policy "Public can read store settings" on public.store_settings
for select to anon, authenticated using (true);
drop policy if exists "Admins manage store settings" on public.store_settings;
create policy "Admins manage store settings" on public.store_settings
for all to authenticated using (public.is_store_admin())
with check (public.is_store_admin());

drop policy if exists "Public can read active products" on public.products;
create policy "Public can read active products" on public.products
for select to anon, authenticated using (active and available or public.is_store_admin());
drop policy if exists "Admins manage products" on public.products;
create policy "Admins manage products" on public.products
for all to authenticated using (public.is_store_admin())
with check (public.is_store_admin());

drop policy if exists "Admins read orders" on public.orders;
create policy "Admins read orders" on public.orders
for select to authenticated using (public.is_store_admin());
drop policy if exists "Admins read activity" on public.order_activity;
create policy "Admins read activity" on public.order_activity
for select to authenticated using (public.is_store_admin());
drop policy if exists "Admins read refunds" on public.refunds;
create policy "Admins read refunds" on public.refunds
for select to authenticated using (public.is_store_admin());
drop policy if exists "Admins manage notifications" on public.admin_notifications;
create policy "Admins manage notifications" on public.admin_notifications
for all to authenticated using (public.is_store_admin())
with check (public.is_store_admin());

revoke all on public.orders, public.order_activity, public.refunds,
  public.admin_notifications, public.store_admins from anon, authenticated;
grant select on public.store_settings, public.products to anon, authenticated;
grant select on public.orders, public.order_activity, public.refunds,
  public.admin_notifications to authenticated;
grant update (reviewed_at) on public.admin_notifications to authenticated;
grant insert, update, delete on public.products, public.store_settings to authenticated;
grant usage, select on all sequences in schema public to authenticated;

revoke all on function public.create_store_order(text,text,text,text,text,text) from public;
grant execute on function public.create_store_order(text,text,text,text,text,text) to anon, authenticated;
revoke all on function public.can_upload_order_receipt(text) from public;
grant execute on function public.can_upload_order_receipt(text) to anon, authenticated;
revoke all on function public.attach_order_receipt(text,text,text,text) from public;
grant execute on function public.attach_order_receipt(text,text,text,text) to anon, authenticated;
revoke all on function public.get_public_order_status(text,text) from public;
grant execute on function public.get_public_order_status(text,text) to anon, authenticated;
revoke all on function public.admin_set_payment_status(text,boolean,text) from public;
grant execute on function public.admin_set_payment_status(text,boolean,text) to authenticated;
revoke all on function public.admin_start_recharge(text) from public;
grant execute on function public.admin_start_recharge(text) to authenticated;
revoke all on function public.admin_complete_recharge(text,text) from public;
grant execute on function public.admin_complete_recharge(text,text) to authenticated;
revoke all on function public.admin_record_refund(text,numeric,text,text) from public;
grant execute on function public.admin_record_refund(text,numeric,text,text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('order-receipts', 'order-receipts', false, 3145728,
    array['image/jpeg','image/png','image/webp']),
  ('admin-proofs', 'admin-proofs', false, 3145728,
    array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set
  public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Customers upload their receipt" on storage.objects;
create policy "Customers upload their receipt" on storage.objects
for insert to anon, authenticated
with check (
  bucket_id = 'order-receipts'
  and public.can_upload_order_receipt(name)
);
drop policy if exists "Admins read private order files" on storage.objects;
create policy "Admins read private order files" on storage.objects
for select to authenticated
using (
  bucket_id in ('order-receipts', 'admin-proofs')
  and public.is_store_admin()
);
drop policy if exists "Admins upload completion proofs" on storage.objects;
create policy "Admins upload completion proofs" on storage.objects
for insert to authenticated
with check (bucket_id = 'admin-proofs' and public.is_store_admin());

commit;

-- After running this script:
-- 1) Create an admin user in Supabase Authentication.
-- 2) In Authentication > Users, copy that user's UUID.
-- 3) Run: insert into public.store_admins (user_id) values ('ADMIN-USER-UUID');
-- Do not enable public order reads or expose service_role credentials.
