-- =====================================================================
-- Ruta Circular · Migración: ubicación, recicladores, premium (demo)
-- Se aplica DESPUÉS de schema.sql
-- =====================================================================

-- 1) ROLES -------------------------------------------------------------
alter table public.profiles
  add column if not exists role text not null default 'user'
  check (role in ('user','collector'));

-- Los usuarios solo pueden editar nombre y foto (NO su rol).
revoke update on public.profiles from authenticated;
grant  update (name, avatar_url) on public.profiles to authenticated;

-- 2) RECOLECCIONES: ubicación, reciclador, prioridad ---------------------
alter table public.pickups
  add column if not exists lat double precision check (lat between -90 and 90),
  add column if not exists lng double precision check (lng between -180 and 180),
  add column if not exists collector_id uuid references auth.users(id),
  add column if not exists accepted_at  timestamptz,
  add column if not exists completed_at timestamptz,
  add column if not exists is_priority  boolean not null default false;

alter table public.pickups drop constraint if exists pickups_status_check;
alter table public.pickups add constraint pickups_status_check
  check (status in ('Pendiente','Aceptada','Completada','Cancelada'));

create index if not exists pickups_open_idx on public.pickups (status, created_at desc);

-- pts pasa de columna generada a columna normal calculada por trigger
-- (así el premium puede multiplicar x1.5 sin que el usuario pueda tocarla)
alter table public.pickups alter column pts drop expression;

-- 3) PREMIUM (DEMO: no hay cobros reales) --------------------------------
create table if not exists public.subscriptions (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  plan       text not null check (plan in ('monthly','annual')),
  status     text not null default 'active' check (status in ('active','cancelled')),
  started_at timestamptz not null default now(),
  expires_at timestamptz not null,
  demo       boolean not null default true
);
alter table public.subscriptions enable row level security;
drop policy if exists "subs_select_own" on public.subscriptions;
create policy "subs_select_own" on public.subscriptions
  for select to authenticated using (user_id = auth.uid());
revoke all on public.subscriptions from anon;
revoke insert, update, delete on public.subscriptions from authenticated;

create or replace function public.is_premium(uid uuid)
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.subscriptions
                  where user_id = uid and status = 'active' and expires_at > now());
$$;
revoke all on function public.is_premium(uuid) from public, anon;
grant execute on function public.is_premium(uuid) to authenticated;

create or replace function public.demo_subscribe(p_plan text)
returns timestamptz
language plpgsql security definer set search_path = public
as $$
declare v_exp timestamptz;
begin
  if auth.uid() is null then raise exception 'Inicia sesión'; end if;
  if p_plan not in ('monthly','annual') then raise exception 'Plan inválido'; end if;
  v_exp := now() + case when p_plan = 'monthly' then interval '1 month' else interval '1 year' end;
  insert into public.subscriptions (user_id, plan, status, started_at, expires_at, demo)
  values (auth.uid(), p_plan, 'active', now(), v_exp, true)
  on conflict (user_id) do update
    set plan = excluded.plan, status = 'active', started_at = now(), expires_at = excluded.expires_at;
  return v_exp;
end;
$$;
revoke all on function public.demo_subscribe(text) from public, anon;
grant execute on function public.demo_subscribe(text) to authenticated;

create or replace function public.cancel_subscription()
returns void
language sql security definer set search_path = public
as $$
  update public.subscriptions set status = 'cancelled' where user_id = auth.uid();
$$;
revoke all on function public.cancel_subscription() from public, anon;
grant execute on function public.cancel_subscription() to authenticated;

-- 4) TRIGGER: puntos y prioridad calculados en el servidor ---------------
create or replace function public.set_pickup_points()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare v_prem boolean := public.is_premium(new.user_id);
begin
  new.pts := round(new.kg * 25 * case when v_prem then 1.5 else 1 end)::integer;
  new.is_priority := v_prem;
  new.status := 'Pendiente';
  new.collector_id := null;
  return new;
end;
$$;
drop trigger if exists pickups_set_points on public.pickups;
create trigger pickups_set_points
  before insert on public.pickups
  for each row execute function public.set_pickup_points();

-- Los usuarios solo pueden insertar estas columnas
revoke insert, update, delete on public.pickups from authenticated;
grant  insert (materials, kg, fecha, hora, direccion, lat, lng) on public.pickups to authenticated;

-- 5) RECICLADORES ---------------------------------------------------------
create table if not exists public.pickup_rejections (
  pickup_id    uuid not null references public.pickups(id) on delete cascade,
  collector_id uuid not null references auth.users(id) on delete cascade,
  created_at   timestamptz not null default now(),
  primary key (pickup_id, collector_id)
);
alter table public.pickup_rejections enable row level security;
revoke all on public.pickup_rejections from anon, authenticated;

create or replace function public.is_collector()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'collector');
$$;
revoke all on function public.is_collector() from public, anon;
grant execute on function public.is_collector() to authenticated;

-- Solicitudes abiertas: coordenadas APROXIMADAS (~1 km) y sin dirección exacta
create or replace function public.collector_open_pickups()
returns table (id uuid, code text, materials text[], kg numeric, pts integer,
               fecha date, hora text, lat_approx double precision,
               lng_approx double precision, is_priority boolean, created_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  return query
    select p.id, p.code, p.materials, p.kg, p.pts, p.fecha, p.hora,
           round(p.lat::numeric, 2)::double precision,
           round(p.lng::numeric, 2)::double precision,
           p.is_priority, p.created_at
      from public.pickups p
     where p.status = 'Pendiente'
       and p.fecha >= current_date
       and not exists (select 1 from public.pickup_rejections r
                        where r.pickup_id = p.id and r.collector_id = auth.uid())
     order by p.is_priority desc, p.created_at asc
     limit 50;
end;
$$;

-- Aceptar: atómico (el primero que acepta se la queda)
create or replace function public.accept_pickup(p_id uuid)
returns table (id uuid, code text, direccion text, lat double precision, lng double precision)
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  return query
    update public.pickups p
       set status = 'Aceptada', collector_id = auth.uid(), accepted_at = now()
     where p.id = p_id and p.status = 'Pendiente'
    returning p.id, p.code, p.direccion, p.lat, p.lng;
  if not found then raise exception 'Otro reciclador ya tomó esta solicitud'; end if;
end;
$$;

create or replace function public.reject_pickup(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  insert into public.pickup_rejections (pickup_id, collector_id)
  values (p_id, auth.uid()) on conflict do nothing;
end;
$$;

create or replace function public.collector_my_pickups()
returns table (id uuid, code text, materials text[], kg numeric, pts integer,
               fecha date, hora text, direccion text, lat double precision,
               lng double precision, status text, accepted_at timestamptz,
               completed_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  return query
    select p.id, p.code, p.materials, p.kg, p.pts, p.fecha, p.hora, p.direccion,
           p.lat, p.lng, p.status, p.accepted_at, p.completed_at
      from public.pickups p
     where p.collector_id = auth.uid()
     order by p.accepted_at desc
     limit 100;
end;
$$;

create or replace function public.complete_pickup(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  update public.pickups
     set status = 'Completada', completed_at = now()
   where id = p_id and collector_id = auth.uid() and status = 'Aceptada';
  if not found then raise exception 'Recolección no encontrada'; end if;
end;
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'collector_open_pickups()', 'accept_pickup(uuid)', 'reject_pickup(uuid)',
    'collector_my_pickups()', 'complete_pickup(uuid)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- Para volver reciclador a una cuenta (ejecutar como administrador):
-- update public.profiles set role = 'collector'
--  where id = (select id from auth.users where email = 'correo@ejemplo.com');
