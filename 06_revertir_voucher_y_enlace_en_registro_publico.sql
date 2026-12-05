-- CARCOVE · 06 · Revertir. Restaura carcove_registrar_servicio_publico exactamente como en la 05
-- (solo referencia, sin número ni enlace). No borra datos: los números ya asignados
-- y los enlaces ya creados siguen siendo válidos.
-- Después de revertir, el botón de WhatsApp simplemente no aparece al registrar (la app lo maneja sola).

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

notify pgrst, 'reload schema';
