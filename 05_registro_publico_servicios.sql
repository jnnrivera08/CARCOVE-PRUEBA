-- =====================================================================
-- CARCOVE · 05 · Registro público de servicios (conductores sin iniciar sesión)
-- Migración ADITIVA. No modifica ni borra tablas, columnas, políticas,
-- funciones ni datos existentes. RLS se mantiene activo. No usa service_role.
--
-- Cómo funciona:
--   1. El conductor abre CARCOVE sin sesión y registra el servicio. El navegador
--      llama a public.carcove_registrar_servicio_publico(p_datos). Esa función
--      (SECURITY DEFINER) toma SOLO una lista blanca de campos operativos,
--      los limpia y valida, y los guarda en public.carcove_servicios_publicos
--      con estado 'pendiente'. Cualquier valor económico que envíe el cliente
--      (valor, recibido, pagos, egresos, rol, creado_por…) se ignora.
--   2. anon NO tiene ningún permiso sobre la tabla: no puede leer, editar ni
--      borrar registros (ni siquiera los que él mismo creó).
--   3. El administrador inicia sesión. La app lee los pendientes (política RLS
--      solo para rol 'administrador'), les asigna el siguiente N.º de voucher,
--      los agrega a sus registros (se sincronizan a carcove_servicios como
--      cualquier voucher) y los marca como 'importado' con
--      public.carcove_servicio_publico_marcar(id, numero).
--   4. El valor queda vacío (null) y el voucher marcado «pendiente de valor»
--      hasta que el administrador lo edita desde «Registros → Editar».
--
-- Requiere: 01_enlaces_publicos_vouchers.sql (carcove_rol_activo, carcove_huella,
--           carcove_agente y la tabla carcove_enlace_intentos para limitar abusos).
-- Ejecutar en Supabase → SQL Editor (una sola vez; se puede volver a ejecutar).
-- Revertir: 05_revertir_registro_publico.sql
-- =====================================================================

do $$
begin
  if to_regprocedure('public.carcove_rol_activo()') is null
     or to_regprocedure('public.carcove_huella()') is null
     or to_regclass('public.carcove_enlace_intentos') is null then
    raise exception 'Falta la migración 01_enlaces_publicos_vouchers.sql: ejecútala primero.';
  end if;
end $$;

-- ---------- 1. Bandeja de servicios registrados por conductores ----------
create table if not exists public.carcove_servicios_publicos (
  id               uuid primary key default gen_random_uuid(),
  datos            jsonb not null check (jsonb_typeof(datos) = 'object'),
  estado           text not null default 'pendiente'
                   check (estado in ('pendiente','importado','descartado')),
  servicio_numero  integer check (servicio_numero is null or servicio_numero > 0),
  importado_por    uuid references auth.users(id),
  importado_en     timestamptz,
  registrado_huella text,   -- md5 de la IP (no se guarda la IP en claro)
  registrado_agente text,   -- user-agent truncado
  creado_en        timestamptz not null default now(),
  constraint carcove_svc_pub_importado_ck check (
    estado <> 'importado' or (servicio_numero is not null and importado_por is not null and importado_en is not null))
);
create index if not exists carcove_svc_pub_estado_idx
  on public.carcove_servicios_publicos (estado, creado_en);

alter table public.carcove_servicios_publicos enable row level security;
revoke all on table public.carcove_servicios_publicos from public, anon, authenticated;
grant select on table public.carcove_servicios_publicos to authenticated;   -- filtrado por la política

drop policy if exists carcove_svc_pub_select on public.carcove_servicios_publicos;
create policy carcove_svc_pub_select on public.carcove_servicios_publicos
  for select to authenticated
  using (public.carcove_rol_activo() = 'administrador');
-- Sin políticas de insert/update/delete: solo se escribe mediante las funciones de abajo.

-- ---------- 2. Limpieza de texto ----------
create or replace function public.carcove_pub_txt(v text, n integer)
returns text language sql immutable set search_path = ''
as $$
  select nullif(left(btrim(regexp_replace(coalesce(v, ''), '[[:cntrl:]]', ' ', 'g')), n), '')
$$;
revoke all on function public.carcove_pub_txt(text, integer) from public, anon, authenticated;

-- ---------- 3. Función pública: registrar un servicio (anon) ----------
create or replace function public.carcove_registrar_servicio_publico(p_datos jsonb)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  h        text := public.carcove_huella();
  v_emp    text; v_pas text; v_ruta text; v_cond text; v_doc text; v_placa text;
  v_fecha  text; v_tipo text; v_firma text; v_urb boolean := false;
  v_pax    jsonb := '[]'::jsonb; v_tray jsonb := '[]'::jsonb;
  v_datos  jsonb; v_id uuid;
begin
  -- Límite de abuso por dispositivo/IP (hash): 20 registros cada 10 minutos.
  if random() < 0.02 then
    delete from public.carcove_enlace_intentos where creado_en < now() - interval '1 day';
  end if;
  if h is not null then
    if (select count(*) from public.carcove_enlace_intentos
          where huella = h and accion = 'registro_publico' and creado_en > now() - interval '10 minutes') >= 20 then
      return jsonb_build_object('ok', false, 'error', 'demasiados_intentos');
    end if;
    insert into public.carcove_enlace_intentos(huella, accion) values (h, 'registro_publico');
  end if;

  if p_datos is null or jsonb_typeof(p_datos) <> 'object' or octet_length(p_datos::text) > 600000 then
    return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'formulario');
  end if;

  -- Lista blanca de campos operativos. Nada económico se lee del cliente.
  v_emp   := public.carcove_pub_txt(p_datos->>'empresa', 200);
  v_pas   := public.carcove_pub_txt(p_datos->>'pasajero', 200);
  v_ruta  := public.carcove_pub_txt(p_datos->>'ruta', 200);
  v_cond  := public.carcove_pub_txt(p_datos->>'conductor', 200);
  v_doc   := public.carcove_pub_txt(p_datos->>'docConductor', 40);
  v_placa := upper(public.carcove_pub_txt(p_datos->>'placa', 12));
  v_fecha := public.carcove_pub_txt(p_datos->>'fechaServicio', 25);
  v_tipo  := public.carcove_pub_txt(p_datos->>'tipoServicio', 120);
  v_firma := p_datos->>'firma';

  if v_emp   is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'empresa');   end if;
  if v_pas   is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'pasajero');  end if;
  if v_ruta  is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'ruta');      end if;
  if v_cond  is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'conductor'); end if;
  if v_doc   is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'docConductor'); end if;
  if v_placa is null then return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'placa');     end if;
  if v_fecha is not null and v_fecha !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?$' then
    return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'fechaServicio');
  end if;
  if v_firma is not null and v_firma <> '' then
    if v_firma !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' or char_length(v_firma) > 300000 then
      return jsonb_build_object('ok', false, 'error', 'datos_invalidos', 'campo', 'firma');
    end if;
  else
    v_firma := null;
  end if;

  -- Servicios urbanos (opcional): pasajeros y trayectos con lista blanca de campos y límites.
  if coalesce(p_datos->>'modalidad', '') = 'urbano' and jsonb_typeof(p_datos->'trayectos') = 'array'
     and jsonb_typeof(p_datos->'pasajeros') = 'array' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'id', left(p->>'id', 40),
             'nombre', public.carcove_pub_txt(p->>'nombre', 120),
             'principal', coalesce(p->'principal' = 'true'::jsonb, false)) order by ord), '[]'::jsonb)
      into v_pax
      from (select p, ord from jsonb_array_elements(p_datos->'pasajeros') with ordinality as x(p, ord)
             where jsonb_typeof(p) = 'object' and coalesce(p->>'id', '') <> ''
               and public.carcove_pub_txt(p->>'nombre', 120) is not null
             limit 300) q;

    select coalesce(jsonb_agg(jsonb_build_object(
             'id', left(coalesce(t->>'id', ''), 40),
             'otro', coalesce(t->'otro' = 'true'::jsonb, false),
             'origen', coalesce(public.carcove_pub_txt(t->>'origen', 200), ''),
             'destino', coalesce(public.carcove_pub_txt(t->>'destino', 200), ''),
             'ruta', coalesce(public.carcove_pub_txt(t->>'ruta', 200), ''),
             'pasajeros', (select coalesce(jsonb_agg(left(i, 40)), '[]'::jsonb)
                             from (select jsonb_array_elements_text(
                                            case when jsonb_typeof(t->'pasajeros') = 'array' then t->'pasajeros' else '[]'::jsonb end) as i
                                   limit 300) ii),
             'obs', coalesce(public.carcove_pub_txt(t->>'obs', 500), '')) order by ord), '[]'::jsonb)
      into v_tray
      from (select t, ord from jsonb_array_elements(p_datos->'trayectos') with ordinality as y(t, ord)
             where jsonb_typeof(t) = 'object' limit 200) q;

    v_urb := jsonb_array_length(v_pax) > 0 and jsonb_array_length(v_tray) > 0;
  end if;

  v_datos := jsonb_build_object(
    'empresa', v_emp, 'pasajero', v_pas, 'ruta', v_ruta,
    'conductor', v_cond, 'docConductor', v_doc, 'placa', v_placa,
    'fechaServicio', v_fecha, 'tipoServicio', v_tipo, 'firma', v_firma);
  if v_urb then
    v_datos := v_datos || jsonb_build_object('modalidad', 'urbano', 'pasajeros', v_pax, 'trayectos', v_tray);
  end if;

  insert into public.carcove_servicios_publicos (datos, registrado_huella, registrado_agente)
  values (v_datos, h, public.carcove_agente())
  returning id into v_id;

  return jsonb_build_object('ok', true, 'referencia', upper(left(replace(v_id::text, '-', ''), 8)));
end
$$;
revoke all on function public.carcove_registrar_servicio_publico(jsonb) from public;
grant execute on function public.carcove_registrar_servicio_publico(jsonb) to anon, authenticated;

-- ---------- 4. Función del administrador: marcar como importado ----------
create or replace function public.carcove_servicio_publico_marcar(p_id uuid, p_numero integer)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare v_n integer;
begin
  if auth.uid() is null or coalesce(public.carcove_rol_activo(), '') <> 'administrador' then
    return jsonb_build_object('ok', false, 'error', 'sin_permiso');
  end if;
  if p_id is null or p_numero is null or p_numero <= 0 then
    return jsonb_build_object('ok', false, 'error', 'datos_invalidos');
  end if;
  update public.carcove_servicios_publicos
     set estado = 'importado', servicio_numero = p_numero,
         importado_por = auth.uid(), importado_en = now()
   where id = p_id and estado = 'pendiente';
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', v_n > 0, 'error', case when v_n = 0 then 'no_encontrado_o_ya_importado' end);
end
$$;
revoke all on function public.carcove_servicio_publico_marcar(uuid, integer) from public, anon;
grant execute on function public.carcove_servicio_publico_marcar(uuid, integer) to authenticated;

-- Refrescar el caché de PostgREST para que las funciones nuevas queden disponibles.
notify pgrst, 'reload schema';
