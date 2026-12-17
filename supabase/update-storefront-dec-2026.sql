-- JHOXX.STORE storefront update:
-- Yape checkout, private customer tracking and current diamond prices.
-- Run once in Supabase SQL Editor after the initial schema.
begin;

update public.store_settings
set yape_phone = '51979985875', updated_at = now()
where id = 1;

drop policy if exists "Public can read active products" on public.products;
create policy "Public can read active products" on public.products
for select to anon, authenticated using (active and available);

-- Single published rate requested by the store owner. Keep both legacy price
-- columns synchronized because older order creation clients may still select
-- the economic/unlimited method field.
update public.products
set economic_price = case id
      when 'diamonds-110' then 3.30
      when 'diamonds-341' then 9.50
      when 'diamonds-572' then 15.50
      when 'diamonds-1166' then 28.50
      when 'diamonds-2400' then 53.00
      when 'diamonds-6160' then 128.00
    end,
    unlimited_price = case id
      when 'diamonds-110' then 3.30
      when 'diamonds-341' then 9.50
      when 'diamonds-572' then 15.50
      when 'diamonds-1166' then 28.50
      when 'diamonds-2400' then 53.00
      when 'diamonds-6160' then 128.00
    end,
    updated_at = now()
where id in (
  'diamonds-110','diamonds-341','diamonds-572',
  'diamonds-1166','diamonds-2400','diamonds-6160'
);

alter table public.orders drop constraint if exists orders_status_check;
alter table public.orders add constraint orders_status_check
  check (status in (
    'payment_pending', 'payment_verification', 'payment_confirmed',
    'recharge_in_progress', 'completed', 'rejected', 'refunded'
  ));

-- Uploaded proof moves a pending order to manual payment verification.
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
      status = 'payment_verification',
      updated_at = now()
  where id = v_order.id;
  insert into public.order_activity (order_id, action)
  values (v_order.id, 'receipt_submitted');
end;
$$;

drop function if exists public.get_public_order_status(text, text);
create function public.get_public_order_status(
  p_order_number text,
  p_access_token text
)
returns table (
  order_number text,
  status text,
  created_at timestamptz,
  updated_at timestamptz,
  rejection_reason text,
  player_id text,
  product_name text,
  unit_price numeric(10,2),
  receipt_path text,
  completed_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select o.order_number, o.status, o.created_at, o.updated_at,
         o.rejection_reason, o.player_id, o.product_name, o.unit_price,
         o.receipt_path, o.completed_at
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
  where order_number = p_order_number
    and status in ('payment_pending', 'payment_verification')
  returning * into v_order;
  if not found then raise exception 'Pedido no encontrado o ya procesado.'; end if;
  insert into public.order_activity (order_id, actor_user_id, action, details)
  values (v_order.id, auth.uid(), v_new_status,
    jsonb_build_object('reason', v_order.rejection_reason));
end;
$$;

create or replace function public.admin_update_order_status(
  p_order_number text,
  p_status text,
  p_rejection_reason text default null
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
  if p_status not in (
    'payment_pending', 'payment_verification', 'payment_confirmed',
    'recharge_in_progress', 'completed', 'rejected', 'refunded'
  ) then raise exception 'Estado inválido.'; end if;
  if p_status = 'rejected' and length(btrim(coalesce(p_rejection_reason, ''))) = 0 then
    raise exception 'Indica el motivo del rechazo.';
  end if;
  update public.orders
  set status = p_status,
      rejection_reason = case when p_status = 'rejected' then btrim(p_rejection_reason) else null end,
      payment_confirmed_at = case
        when p_status in ('payment_confirmed','recharge_in_progress','completed') then coalesce(payment_confirmed_at, now())
        else payment_confirmed_at
      end,
      completed_at = case when p_status = 'completed' then coalesce(completed_at, now()) else completed_at end,
      updated_at = now()
  where order_number = p_order_number
  returning * into v_order;
  if not found then raise exception 'Pedido no encontrado.'; end if;
  insert into public.order_activity (order_id, actor_user_id, action, details)
  values (v_order.id, auth.uid(), 'status_changed',
    jsonb_build_object('status', p_status, 'reason', v_order.rejection_reason));
end;
$$;

revoke all on function public.attach_order_receipt(text,text,text,text) from public;
grant execute on function public.attach_order_receipt(text,text,text,text) to anon, authenticated;
revoke all on function public.get_public_order_status(text,text) from public;
grant execute on function public.get_public_order_status(text,text) to anon, authenticated;
revoke all on function public.admin_set_payment_status(text,boolean,text) from public;
grant execute on function public.admin_set_payment_status(text,boolean,text) to authenticated;
revoke all on function public.admin_update_order_status(text,text,text) from public;
grant execute on function public.admin_update_order_status(text,text,text) to authenticated;

commit;
