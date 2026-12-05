-- CARCOVE · 06 · Pruebas. Ejecutar DESPUÉS de 06 en Supabase → SQL Editor.
-- Todo se revierte (no deja datos).

begin;
set local role anon;

-- A) Registro válido → esperado: {"ok": true, "referencia": "...", "numero": N, "token": "<64 hex>", "expira_en": "..."}
select public.carcove_registrar_servicio_publico(jsonb_build_object(
  'empresa','EMPRESA PRUEBA','pasajero','Pasajero Prueba','ruta','Medellín → Rionegro',
  'conductor','Conductor Prueba','docConductor','123456','placa','abc123','fechaServicio','2026-12-05T10:00',
  'valor', 999999));

-- B) Un segundo registro recibe el número siguiente (N + 1), nunca el mismo.
select public.carcove_registrar_servicio_publico(jsonb_build_object(
  'empresa','EMPRESA PRUEBA','pasajero','Pasajero 2','ruta','Rionegro → Medellín',
  'conductor','Conductor Prueba','docConductor','123456','placa','abc123'));

-- C) El enlace devuelto en A funciona para el cliente (copia aquí el token de A):
-- select public.carcove_voucher_publico('<token de A>');
--   → ok true, datos.n = N, sin valor ni campos de cobro.
rollback;

-- D) De extremo a extremo (app publicada):
--   1. Ventana privada (sin sesión) → registrar servicio → el mensaje muestra «Voucher N.º XXXX»
--      y el botón «Compartir por WhatsApp».
--   2. Pulsarlo → WhatsApp abre con: «Hola, te comparto el voucher del servicio N.º XXXX: https://…/voucher/<token>».
--   3. Abrir ese enlace → muestra el voucher N.º XXXX para que el cliente lo diligencie.
--   4. Ingresar como administrador → «Registros»: el servicio aparece con ese MISMO N.º (pendiente de valor);
--      en su detalle se ve el mismo enlace activo.
