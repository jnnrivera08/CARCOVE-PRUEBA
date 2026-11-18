-- =====================================================================
-- CARCOVE · 04 · Servicios urbanos en el enlace público del voucher
-- Migración ADITIVA. No crea tablas, no modifica ni borra tablas, columnas,
-- políticas, funciones existentes, vouchers ni enlaces.
--
-- Dónde se guardan los servicios urbanos:
--   Igual que el resto del voucher, dentro de public.carcove_servicios.datos (JSONB),
--   que el frontend ya sincroniza completo (upsert por creado_por + numero) y que
--   ya está protegido por las políticas RLS actuales de esa tabla:
--     datos.modalidad  = 'urbano'                       (solo en vouchers de esta modalidad)
--     datos.pasajeros  = [{id, nombre, principal}]      (lista única de pasajeros del voucher)
--     datos.trayectos  = [{id, otro, origen, destino, ruta, pasajeros:[id,...], obs}]
--   El orden del arreglo es el orden de los trayectos. Cada trayecto referencia a los
--   pasajeros por id, así un pasajero nunca se duplica. Los vouchers sin estos campos
--   (todos los históricos) no cambian.
--
-- Qué agrega este archivo:
--   La función pública carcove_voucher_publico_trayectos(p_token): con un token de
--   enlace válido devuelve SOLO origen, destino, nombres de pasajeros y observaciones
--   de los trayectos (nunca valores económicos). La función carcove_voucher_publico
--   existente no se toca. Si este archivo no se ejecuta, el enlace del cliente sigue
--   funcionando igual que hoy, solo que sin el detalle de desplazamientos.
--
-- Requiere: 01_enlaces_publicos_vouchers.sql (tabla carcove_voucher_enlaces y
-- funciones carcove_huella / tabla carcove_enlace_intentos) y la tabla existente
-- public.carcove_servicios(creado_por, numero, datos).
-- Ejecutar en Supabase → SQL Editor (una sola vez; se puede volver a ejecutar).
-- =====================================================================

create or replace function public.carcove_voucher_publico_trayectos(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  e   public.carcove_voucher_enlaces;
  h   text := public.carcove_huella();
  v_d jsonb;
  v_pax jsonb;
  v_pp  jsonb;
  v_t   jsonb;
begin
  -- Mismo control de abuso que carcove_voucher_publico.
  if h is not null and (select count(*) from public.carcove_enlace_intentos
        where huella = h and accion = 'fallo' and creado_en > now() - interval '10 minutes') >= 20 then
    return jsonb_build_object('ok', false, 'error', 'demasiados_intentos');
  end if;

  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then
    if h is not null then insert into public.carcove_enlace_intentos(huella, accion) values (h, 'fallo'); end if;
    return jsonb_build_object('ok', false, 'error', 'no_disponible');
  end if;

  select * into e from public.carcove_voucher_enlaces where token = p_token;
  if not found or e.estado = 'revocado' or e.expira_en < now() then
    if h is not null then insert into public.carcove_enlace_intentos(huella, accion) values (h, 'fallo'); end if;
    return jsonb_build_object('ok', false, 'error', 'no_disponible');
  end if;

  -- El voucher del mismo usuario que creó el enlace (misma regla que usa el frontend: creado_por + numero).
  select s.datos into v_d
    from public.carcove_servicios s
   where s.creado_por = e.creado_por and s.numero::text = e.servicio_numero::text
   limit 1;

  if v_d is null or jsonb_typeof(v_d) <> 'object'
     or coalesce(v_d->>'modalidad', '') <> 'urbano'
     or jsonb_typeof(v_d->'trayectos') is distinct from 'array'
     or jsonb_array_length(v_d->'trayectos') = 0 then
    return jsonb_build_object('ok', true, 'urbano', null);
  end if;

  v_pax := case when jsonb_typeof(v_d->'pasajeros') = 'array' then v_d->'pasajeros' else '[]'::jsonb end;

  -- Pasajeros del servicio principal (en el orden registrado).
  select coalesce(jsonb_agg(left(p->>'nombre', 120) order by ord), '[]'::jsonb) into v_pp
    from jsonb_array_elements(v_pax) with ordinality as x(p, ord)
   where jsonb_typeof(p) = 'object' and p->'principal' = 'true'::jsonb
     and coalesce(btrim(p->>'nombre'), '') <> '';

  -- Trayectos en su orden, con los nombres de sus pasajeros resueltos por id. Lista blanca de campos.
  select coalesce(jsonb_agg(jsonb_build_object(
           'o',    left(coalesce(t->>'origen', ''), 200),
           'de',   left(coalesce(t->>'destino', ''), 200),
           'otro', coalesce(t->'otro' = 'true'::jsonb, false),
           'ruta', left(coalesce(t->>'ruta', ''), 200),
           'obs',  left(coalesce(t->>'obs', ''), 500),
           'p',    (select coalesce(jsonb_agg(left(p->>'nombre', 120) order by pord), '[]'::jsonb)
                      from jsonb_array_elements(v_pax) with ordinality as y(p, pord)
                     where jsonb_typeof(p) = 'object'
                       and coalesce(btrim(p->>'nombre'), '') <> ''
                       and jsonb_typeof(t->'pasajeros') = 'array'
                       and (t->'pasajeros') ? (p->>'id'))
         ) order by tord), '[]'::jsonb) into v_t
    from (select t, tord from jsonb_array_elements(v_d->'trayectos') with ordinality as z(t, tord)
           where jsonb_typeof(t) = 'object' limit 200) as tt;

  return jsonb_build_object('ok', true, 'urbano', jsonb_build_object('pp', v_pp, 't', v_t));
end
$$;
revoke all on function public.carcove_voucher_publico_trayectos(text) from public;
grant execute on function public.carcove_voucher_publico_trayectos(text) to anon, authenticated;

-- Refrescar el caché de PostgREST para que la función quede disponible.
notify pgrst, 'reload schema';
