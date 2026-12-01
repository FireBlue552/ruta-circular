-- Migración 3 · Administrador que aprueba recicladores + aviso por correo
-- (ya aplicada en Supabase como "admin_aprobacion_recicladores")
create table if not exists public.app_admins (user_id uuid primary key references auth.users(id) on delete cascade);
alter table public.app_admins enable row level security;
revoke all on public.app_admins from anon, authenticated;
insert into public.app_admins (user_id) select id from auth.users where lower(email) = 'josvalle7889@gmail.com' on conflict do nothing;

create or replace function public.is_admin() returns boolean language sql stable security definer set search_path = public
as $$ select exists (select 1 from public.app_admins where user_id = auth.uid()); $$;

alter table public.collector_profiles add column if not exists admin_notified_at timestamptz;
-- register_collector: al reenviar la solicitud se reinicia admin_notified_at (ver función en Supabase)

-- admin_list_collectors(), admin_review_collector(uuid, boolean): solo si is_admin()
-- prepare_admin_notification(uuid), admin_emails(): solo service_role (Edge Function notify-admin)
-- Para agregar otro administrador:
--   insert into public.app_admins select id from auth.users where email = 'otro@correo.com';

-- Migración 4 · Avisos de pedido aceptado (ya aplicada como "avisos_pedido_aceptado")
--  pickups.accept_notified_at; collector_my_pickups() ahora incluye `requester` (nombre de pila);
--  my_pickup_collectors(): el usuario ve nombre de pila, vehículo y celular de quien aceptó;
--  prepare_accept_notification(): solo service_role (Edge Function notify-accepted).
