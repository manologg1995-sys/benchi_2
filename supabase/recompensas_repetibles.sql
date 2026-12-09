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

-- 3) Usar recompensas. El alumno pulsa "Usar" en Mis recompensas: se le resta 1
--    y queda un aviso pendiente para el profesor, que lo marca como hecho o lo devuelve.
create table if not exists public.market_item_uses (
  id uuid primary key default gen_random_uuid(),
  class_id uuid not null references public.classes(id) on delete cascade,
  student_id uuid not null references public.profiles(id) on delete cascade,
  item_id uuid not null references public.market_items(id) on delete cascade,
  item_name text not null,
  status text not null default 'pendiente' check (status in ('pendiente','hecho','devuelto')),
  used_at timestamptz not null default now(),
  resolved_at timestamptz
);
create index if not exists market_item_uses_class_idx on public.market_item_uses (class_id, status, used_at desc);
create index if not exists market_item_uses_student_idx on public.market_item_uses (student_id, used_at desc);

alter table public.market_item_uses enable row level security;
drop policy if exists "ver usos de recompensas" on public.market_item_uses;
create policy "ver usos de recompensas" on public.market_item_uses
  for select using (student_id = auth.uid() or is_teacher_of(class_id));
-- Sin políticas de insert/update/delete: solo se cambia mediante las funciones de abajo.

create or replace function public.use_market_item(p_item uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_item market_items%rowtype; v_student uuid := auth.uid(); v_qty integer;
begin
  if v_student is null then raise exception 'No autenticado'; end if;
  select * into v_item from market_items where id = p_item;
  if not found then raise exception 'Recompensa no encontrada'; end if;
  select quantity into v_qty from student_market_inventory
    where student_id = v_student and item_id = p_item for update;
  if not found or v_qty < 1 then raise exception 'No te quedan unidades de esta recompensa'; end if;
  update student_market_inventory set quantity = quantity - 1
    where student_id = v_student and item_id = p_item;
  insert into market_item_uses (class_id, student_id, item_id, item_name)
    values (v_item.class_id, v_student, p_item, v_item.name);
end; $$;

-- p_action: 'hecho' (el profesor ya la ha aplicado) o 'devuelto' (se le devuelve la unidad al alumno)
create or replace function public.resolve_market_use(p_use uuid, p_action text)
returns void language plpgsql security definer set search_path = public as $$
declare v_use market_item_uses%rowtype;
begin
  if p_action not in ('hecho','devuelto') then raise exception 'Acción no válida'; end if;
  select * into v_use from market_item_uses where id = p_use for update;
  if not found then raise exception 'Uso no encontrado'; end if;
  if not is_teacher_of(v_use.class_id) then raise exception 'Solo el profesor de la clase puede hacer esto'; end if;
  if v_use.status <> 'pendiente' then raise exception 'Este uso ya está resuelto'; end if;
  update market_item_uses set status = p_action, resolved_at = now() where id = p_use;
  if p_action = 'devuelto' then
    insert into student_market_inventory (student_id, item_id, quantity)
      values (v_use.student_id, v_use.item_id, 1)
      on conflict (student_id, item_id)
      do update set quantity = student_market_inventory.quantity + 1;
  end if;
end; $$;

revoke execute on function public.use_market_item(uuid) from public, anon;
revoke execute on function public.resolve_market_use(uuid, text) from public, anon;
grant execute on function public.use_market_item(uuid) to authenticated;
grant execute on function public.resolve_market_use(uuid, text) to authenticated;

-- 4) Al eliminar a un alumno de un aula, borrar también sus usos de recompensas en ella.
create or replace function public.remove_student(p_class uuid, p_student uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_teacher_of(p_class) then
    raise exception 'Solo el profesor de la clase puede eliminar alumnos';
  end if;
  if not exists (select 1 from class_members where class_id = p_class and student_id = p_student) then
    raise exception 'Ese alumno no está en esta aula';
  end if;

  delete from horse_bets where class_id = p_class and student_id = p_student;
  delete from market_item_uses where class_id = p_class and student_id = p_student;
  delete from student_market_inventory smi using market_items mi
    where mi.id = smi.item_id and mi.class_id = p_class and smi.student_id = p_student;
  delete from student_avatar_inventory sai using avatar_items ai
    where ai.id = sai.item_id and ai.class_id = p_class and sai.student_id = p_student;
  delete from points_log where class_id = p_class and student_id = p_student;
  delete from class_members where class_id = p_class and student_id = p_student;
end; $$;
