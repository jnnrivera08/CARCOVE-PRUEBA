-- =====================================================================
-- CARCOVE · 06 · Número de voucher y enlace al registrar un servicio (conductores sin sesión)
-- Migración que SOLO reemplaza la función public.carcove_registrar_servicio_publico(jsonb).
-- No crea ni borra tablas, columnas, políticas RLS ni otras funciones. No usa service_role.
--
-- Por qué es necesaria:
--   Con la 05, el conductor (anon) recibía solo una «referencia»; el N.º de voucher lo
--   asignaba después el navegador del administrador al importar, y el enlace solo podía
--   crearlo un usuario con sesión. Por eso no había número ni enlace que compartir por
--   WhatsApp justo después de registrar.
--
-- Qué cambia (todo dentro de la misma transacción del registro):
--   1. Se asigna el N.º de voucher con la MISMA regla del sistema: máximo número existente
--      + 1, mínimo 3901. Se consideran los vouchers del administrador en carcove_servicios
--      y los ya asignados en carcove_servicios_publicos. Un candado (advisory lock) evita
--      que dos registros simultáneos reciban el mismo número.
--   2. El número queda en carcove_servicios_publicos.servicio_numero (columna existente).
--      Al importar, la app del administrador usa ESE número (no crea otro ni duplica).
--   3. Se crea UN enlace en carcove_voucher_enlaces (tabla existente), igual al que genera
--      «Generar enlace público»: token de 64 hex, 30 días, solo datos sin valores económicos.
--      Queda a nombre del administrador (el último que importó servicios de conductores o,
--      si nunca se ha importado, el administrador activo), para que lo vea en el detalle del voucher.
--   4. Devuelve además: numero, token y expira_en. Si no hay un administrador activo,
--      el registro se guarda igual que antes (solo referencia), sin número ni enlace.
--
-- Requiere: 01 y 05 ejecutadas. Ejecutar en Supabase → SQL Editor (se puede volver a ejecutar).
-- Revertir: 06_revertir_voucher_y_enlace_en_registro_publico.sql
-- =====================================================================

do $$
begin
  if to_regprocedure('public.carcove_registrar_servicio_publico(jsonb)') is null
     or to_regclass('public.carcove_servicios_publicos') is null
     or to_regclass('public.carcove_voucher_enlaces') is null then
    raise exception 'Faltan las migraciones 01 y 05: ejecútalas primero.';
  end if;
end $$;

create or replace function public.carcove_registrar_servicio_publico(p_datos jsonb)
returns jsonb language plpgsql volatile security definer set search_path = ''
as $$
declare
  h        text := public.carcove_huella();
  v_emp    text; v_pas text; v_ruta text; v_cond text; v_doc text; v_placa text;
  v_fecha  text; v_tipo text; v_firma text; v_urb boolean := false;
  v_pax    jsonb := '[]'::jsonb; v_tray jsonb := '[]'::jsonb;
  v_datos  jsonb; v_id uuid;
  -- 06: número de voucher y enlace
  v_admin  uuid; v_num integer; v_token text; v_exp timestamptz; v_pub jsonb;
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

  -- ---------- 06 · Administrador dueño del voucher ----------
  -- El último administrador activo que importó servicios de conductores; si no hay, el administrador activo.
  select x.importado_por into v_admin
    from public.carcove_servicios_publicos x
    join public.carcove_perfiles pf on pf.usuario_id = x.importado_por
   where x.importado_por is not null and pf.activo is true and pf.rol::text = 'administrador'
   order by x.importado_en desc nulls last
   limit 1;
  if v_admin is null then
    select pf.usuario_id into v_admin
      from public.carcove_perfiles pf
     where pf.activo is true and pf.rol::text = 'administrador'
     order by pf.usuario_id
     limit 1;
  end if;

  -- ---------- 06 · N.º de voucher (misma regla del sistema: máximo + 1, mínimo 3901) ----------
  if v_admin is not null then
    perform pg_advisory_xact_lock(hashtext('carcove_numero_voucher'));
    select greatest(3900,
             coalesce((select max(case when s.numero::text ~ '^\d{1,9}$' then s.numero::text::integer end)
                         from public.carcove_servicios s where s.creado_por = v_admin), 0),
             coalesce((select max(x.servicio_numero) from public.carcove_servicios_publicos x), 0)) + 1
      into v_num;
  end if;

  insert into public.carcove_servicios_publicos (datos, servicio_numero, registrado_huella, registrado_agente)
  values (v_datos, v_num, h, public.carcove_agente())
  returning id into v_id;

  if v_num is null then
    return jsonb_build_object('ok', true, 'referencia', upper(left(replace(v_id::text, '-', ''), 8)));
  end if;

  -- ---------- 06 · Enlace del voucher (mismo formato que «Generar enlace público») ----------
  -- Solo datos visibles para el cliente: nunca valor, cobros ni pagos.
  v_pub := jsonb_build_object(
    'n',  v_num,
    'f',  coalesce(v_fecha, to_char(now() at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI')),
    'e',  v_emp, 'p', v_pas, 'r', v_ruta, 't', coalesce(v_tipo, ''),
    'k',  v_cond, 'kd', v_doc, 'pl', v_placa);
  if v_urb then
    v_pub := v_pub || jsonb_build_object('u', jsonb_build_object(
      'pp', (select coalesce(jsonb_agg(p->>'nombre' order by ord), '[]'::jsonb)
               from jsonb_array_elements(v_pax) with ordinality as a(p, ord)
              where p->'principal' = 'true'::jsonb),
      't',  (select coalesce(jsonb_agg(jsonb_build_object(
                'o', t->>'origen', 'de', t->>'destino', 'otro', coalesce(t->'otro' = 'true'::jsonb, false),
                'ruta', t->>'ruta', 'obs', t->>'obs',
                'p', (select coalesce(jsonb_agg(p->>'nombre' order by pord), '[]'::jsonb)
                        from jsonb_array_elements(v_pax) with ordinality as b(p, pord)
                       where (t->'pasajeros') ? (p->>'id'))) order by tord), '[]'::jsonb)
               from jsonb_array_elements(v_tray) with ordinality as c(t, tord))));
  end if;

  v_token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');  -- 64 hex, CSPRNG
  v_exp := now() + interval '30 days';
  insert into public.carcove_voucher_enlaces (creado_por, servicio_numero, token, datos_publicos, expira_en)
  values (v_admin, v_num, v_token, v_pub, v_exp);

  return jsonb_build_object('ok', true, 'referencia', upper(left(replace(v_id::text, '-', ''), 8)),
                            'numero', v_num, 'token', v_token, 'expira_en', v_exp);
end
$$;
revoke all on function public.carcove_registrar_servicio_publico(jsonb) from public;
grant execute on function public.carcove_registrar_servicio_publico(jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
