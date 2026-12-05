-- CARCOVE · 05 · Pruebas del registro público. Ejecutar DESPUÉS de 05 en Supabase → SQL Editor.
-- Cada bloque indica el resultado esperado. Todo se revierte (no deja datos).

begin;
set local role anon;

-- A) anon puede registrar un servicio válido                → esperado: {"ok": true, "referencia": "XXXXXXXX"}
select public.carcove_registrar_servicio_publico(jsonb_build_object(
  'empresa','EMPRESA PRUEBA','pasajero','Pasajero Prueba','ruta','Medellín → Rionegro',
  'conductor','Conductor Prueba','docConductor','123456','placa','abc123','fechaServicio','2026-12-05T10:00',
  -- Campos que el cliente NO debe poder fijar: deben ignorarse.
  'valor', 999999, 'valorRecibido', 999999, 'creado_por', '00000000-0000-0000-0000-000000000000', 'rol', 'administrador'));

-- B) Faltan datos obligatorios                               → esperado: {"ok": false, "error": "datos_invalidos", "campo": "empresa"}
select public.carcove_registrar_servicio_publico('{"pasajero":"x"}'::jsonb);

-- C) anon NO puede leer la bandeja                           → esperado: ERROR "permission denied for table carcove_servicios_publicos"
-- select * from public.carcove_servicios_publicos;

-- D) anon NO puede marcar/importar                           → esperado: ERROR "permission denied for function carcove_servicio_publico_marcar"
-- select public.carcove_servicio_publico_marcar(gen_random_uuid(), 1);

-- E) anon NO puede escribir directamente                     → esperado: ERROR "permission denied"
-- insert into public.carcove_servicios_publicos(datos) values ('{}');
rollback;

-- F) Verificar (como propietario, en el SQL Editor) que lo guardado no trae valores económicos:
--    select id, estado, datos, creado_en from public.carcove_servicios_publicos order by creado_en desc limit 5;
--    → «datos» solo debe tener empresa, pasajero, ruta, conductor, docConductor, placa, fechaServicio, tipoServicio, firma
--      (y modalidad/pasajeros/trayectos si es servicio urbano). Nunca valor ni campos de cobro.

-- G) Prueba de extremo a extremo (desde la app publicada):
--    1. Abrir CARCOVE en una ventana privada (sin sesión) → registrar un servicio → ver la confirmación.
--    2. Ingresar como administrador → «Registros»: aparece con la etiqueta «Pendiente de valor».
--    3. «Editar» → escribir el valor en «Sección 3 · Valor y recibo» → «Actualizar voucher».
--    4. Aquí: select estado, servicio_numero, importado_en from public.carcove_servicios_publicos order by creado_en desc limit 5;
--       → estado = 'importado' con el número de voucher asignado.
