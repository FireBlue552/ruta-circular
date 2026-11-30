-- =====================================================================
-- Ruta Circular · Migración 2: registro de recicladores + avisos por correo
-- Se aplica DESPUÉS de migration_recolector_premium.sql
-- =====================================================================

-- 1) SOLICITUD / PERFIL DE RECICLADOR ------------------------------------
-- Datos mínimos (sin número de documento: minimización de datos, Ley 1581).
create table if not exists public.collector_profiles (
  user_id          uuid primary key references auth.users(id) on delete cascade,
  full_name        text not null check (char_length(full_name) between 3 and 80),
  phone            text not null check (phone ~ '^[0-9+ ]{7,16}$'),
  vehicle          text not null check (vehicle in ('A pie','Bicicleta','Moto','Carro','Carretilla')),
  zone             text not null check (char_length(zone) between 2 and 60),
  materials        text[] not null
                   check (cardinality(materials) between 1 and 6
                          and materials <@ array['Cartón','Plástico','Vidrio','Metal','Papel','Otros']),
  experience       text check (char_length(experience) <= 300),
  accepted_terms_at timestamptz not null,
  status           text not null default 'pending' check (status in ('pending','approved','rejected')),
  notify_email     boolean not null default true,
  last_lat         double precision check (last_lat between -90 and 90),
  last_lng         double precision check (last_lng between -180 and 180),
  last_seen_at     timestamptz,
  last_emailed_at  timestamptz,
  created_at       timestamptz not null default now(),
  reviewed_at      timestamptz
);
alter table public.collector_profiles enable row level security;
drop policy if exists "cp_select_own" on public.collector_profiles;
create policy "cp_select_own" on public.collector_profiles
  for select to authenticated using (user_id = auth.uid());
revoke all on public.collector_profiles from anon, authenticated;
grant select on public.collector_profiles to authenticated;   -- escribir solo por funciones

-- 2) REGISTRO (el usuario NO puede aprobarse a sí mismo) ------------------
create or replace function public.register_collector(
  p_full_name text, p_phone text, p_vehicle text, p_zone text,
  p_materials text[], p_experience text, p_terms boolean)
returns text
language plpgsql security definer set search_path = public
as $$
declare v_old text;
begin
  if auth.uid() is null then raise exception 'Inicia sesión'; end if;
  if not coalesce(p_terms, false) then raise exception 'Debes aceptar el tratamiento de datos'; end if;
  select status into v_old from public.collector_profiles where user_id = auth.uid();
  if v_old = 'approved' then raise exception 'Tu cuenta ya está aprobada'; end if;
  insert into public.collector_profiles
    (user_id, full_name, phone, vehicle, zone, materials, experience, accepted_terms_at, status)
  values (auth.uid(), trim(p_full_name), trim(p_phone), p_vehicle, trim(p_zone),
          p_materials, nullif(trim(coalesce(p_experience,'')), ''), now(), 'pending')
  on conflict (user_id) do update
    set full_name = excluded.full_name, phone = excluded.phone, vehicle = excluded.vehicle,
        zone = excluded.zone, materials = excluded.materials, experience = excluded.experience,
        accepted_terms_at = now(), status = 'pending', reviewed_at = null;
  return 'pending';
end;
$$;

-- 3) APROBACIÓN: solo el equipo (rol postgres / service_role) -------------
create or replace function public.review_collector(p_email text, p_approve boolean)
returns text
language plpgsql security definer set search_path = public
as $$
declare v_id uuid;
begin
  select id into v_id from auth.users where lower(email) = lower(p_email);
  if v_id is null then raise exception 'No existe ese correo'; end if;
  update public.collector_profiles
     set status = case when p_approve then 'approved' else 'rejected' end, reviewed_at = now()
   where user_id = v_id;
  if not found then raise exception 'Esa persona no ha enviado solicitud'; end if;
  update public.profiles set role = case when p_approve then 'collector' else 'user' end where id = v_id;
  return case when p_approve then 'approved' else 'rejected' end;
end;
$$;
revoke all on function public.review_collector(text, boolean) from public, anon, authenticated;

-- 4) UBICACIÓN ACTUAL Y AJUSTES ------------------------------------------
create or replace function public.collector_ping(p_lat double precision, p_lng double precision)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  if p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'Ubicación inválida'; end if;
  update public.collector_profiles
     set last_lat = p_lat, last_lng = p_lng, last_seen_at = now()
   where user_id = auth.uid();
end;
$$;

create or replace function public.collector_set_notify(p_on boolean)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  update public.collector_profiles set notify_email = coalesce(p_on, true) where user_id = auth.uid();
end;
$$;

create or replace function public.collector_stats()
returns table (done bigint, active bigint, kg numeric, pts bigint)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_collector() then raise exception 'No autorizado'; end if;
  return query
    select count(*) filter (where status = 'Completada'),
           count(*) filter (where status = 'Aceptada'),
           coalesce(sum(p.kg) filter (where status = 'Completada'), 0),
           coalesce(sum(p.pts) filter (where status = 'Completada'), 0)::bigint
      from public.pickups p where p.collector_id = auth.uid();
end;
$$;

do $$
declare f text;
begin
  foreach f in array array[
    'register_collector(text,text,text,text,text[],text,boolean)',
    'collector_ping(double precision,double precision)',
    'collector_set_notify(boolean)', 'collector_stats()'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- 5) AVISOS POR CORREO (solo los usa la Edge Function con service_role) -----
alter table public.pickups add column if not exists notified_at timestamptz;

-- Marca la solicitud como "avisada" una sola vez y solo si es del usuario dado.
create or replace function public.prepare_pickup_notification(p_pickup uuid, p_user uuid)
returns table (id uuid, code text, materials text[], kg numeric, pts integer,
               fecha date, hora text, lat double precision, lng double precision, is_priority boolean)
language plpgsql security definer set search_path = public
as $$
begin
  return query
    update public.pickups p set notified_at = now()
     where p.id = p_pickup and p.user_id = p_user and p.status = 'Pendiente'
       and p.notified_at is null and p.lat is not null and p.lng is not null
    returning p.id, p.code, p.materials, p.kg, p.pts, p.fecha, p.hora, p.lat, p.lng, p.is_priority;
end;
$$;

-- Recicladores aprobados, con avisos activos y ubicación reciente a ≤ 8 km (máx. 10)
create or replace function public.notify_targets(p_lat double precision, p_lng double precision)
returns table (collector_id uuid, email text, full_name text, dist_km numeric)
language plpgsql security definer set search_path = public
as $$
begin
  return query
    with c as (
      select cp.user_id, u.email::text as em, cp.full_name as nm,
             12742 * asin(sqrt(
               power(sin(radians(cp.last_lat - p_lat) / 2), 2) +
               cos(radians(p_lat)) * cos(radians(cp.last_lat)) *
               power(sin(radians(cp.last_lng - p_lng) / 2), 2))) as d
        from public.collector_profiles cp
        join auth.users u on u.id = cp.user_id
        join public.profiles pr on pr.id = cp.user_id and pr.role = 'collector'
       where cp.status = 'approved' and cp.notify_email
         and cp.last_lat is not null and cp.last_seen_at > now() - interval '24 hours'
         and (cp.last_emailed_at is null or cp.last_emailed_at < now() - interval '3 minutes')
    ), pick as (
      select * from c where d <= 8 order by d limit 10
    ), upd as (
      update public.collector_profiles x set last_emailed_at = now()
        from pick where x.user_id = pick.user_id returning x.user_id
    )
    select pick.user_id, pick.em, pick.nm, round(pick.d::numeric, 1) from pick join upd on upd.user_id = pick.user_id;
end;
$$;

revoke all on function public.prepare_pickup_notification(uuid, uuid) from public, anon, authenticated;
revoke all on function public.notify_targets(double precision, double precision) from public, anon, authenticated;
grant execute on function public.prepare_pickup_notification(uuid, uuid) to service_role;
grant execute on function public.notify_targets(double precision, double precision) to service_role;

-- Aprobar a alguien (ejecutar como administrador):
--   select public.review_collector('correo@ejemplo.com', true);
