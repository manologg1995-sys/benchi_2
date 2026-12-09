-- Recompensas repetibles (diciembre 2026). Se puede ejecutar varias veces.
-- Antes cada recompensa del mercado solo se podía canjear una vez por alumno.
-- Ahora el alumno puede comprar la misma recompensa tantas veces como quiera
-- (si tiene puntos) y se acumula en su inventario "Mis recompensas" con una cantidad.

-- 1) Cantidad en el inventario (las filas que ya existían valen 1).
alter table public.student_market_inventory
  add column if not exists quantity integer not null default 1;
alter table public.student_market_inventory
  drop constraint if exists student_market_inventory_quantity_check;
alter table public.student_market_inventory
  add constraint student_market_inventory_quantity_check check (quantity >= 0);

-- 2) Compra: si ya la tiene, suma 1 a la cantidad en lugar de fallar.
create or replace function public.buy_market_item(p_item uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_item market_items%rowtype; v_student uuid := auth.uid(); v_pts integer;
begin
  if v_student is null then raise exception 'No autenticado'; end if;
  select * into v_item from market_items where id = p_item;
  if not found then raise exception 'Recompensa no encontrada'; end if;
  select points into v_pts from class_members
    where student_id = v_student and class_id = v_item.class_id for update;
  if not found then raise exception 'No perteneces a esta aula'; end if;
  if v_pts < v_item.cost then raise exception 'No tienes puntos suficientes'; end if;
  update class_members set points = points - v_item.cost where student_id = v_student and class_id = v_item.class_id;
  insert into student_market_inventory (student_id, item_id, quantity, acquired_at)
    values (v_student, p_item, 1, now())
    on conflict (student_id, item_id)
    do update set quantity = student_market_inventory.quantity + 1, acquired_at = now();
  insert into points_log (class_id, student_id, delta, reason, type)
    values (v_item.class_id, v_student, -v_item.cost, 'Canje de recompensa: ' || v_item.name, 'compra');
end; $$;

revoke execute on function public.buy_market_item(uuid) from public, anon;
grant execute on function public.buy_market_item(uuid) to authenticated;
