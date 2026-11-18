-- CARCOVE · 04 · Pruebas y consultas de verificación. Ejecutar DESPUÉS de 04 en Supabase → SQL Editor.
-- Solo lectura (las pruebas como anon se revierten con rollback).

begin;
set local role anon;
-- A) token inválido                                 → esperado: {"ok": false, "error": "no_disponible"}
select public.carcove_voucher_publico_trayectos('abc');
-- B) token con formato válido pero inexistente      → esperado: {"ok": false, "error": "no_disponible"}
select public.carcove_voucher_publico_trayectos(repeat('a', 64));
rollback;

-- C) Vouchers con servicios urbanos: cantidad de pasajeros y de trayectos.
select numero, datos->>'empresa' as empresa,
       jsonb_array_length(coalesce(datos->'pasajeros', '[]'::jsonb)) as pasajeros,
       jsonb_array_length(coalesce(datos->'trayectos', '[]'::jsonb)) as trayectos
from public.carcove_servicios
where datos->>'modalidad' = 'urbano'
order by numero desc limit 20;

-- D) Detalle trayecto ↔ pasajeros (relación por id) de los vouchers urbanos más recientes.
select s.numero, t.ord as trayecto,
       coalesce(nullif(t.t->>'origen', ''), t.t->>'ruta') as origen_o_ruta, t.t->>'destino' as destino,
       (select string_agg(p->>'nombre', ', ' order by po)
          from jsonb_array_elements(s.datos->'pasajeros') with ordinality as y(p, po)
         where (t.t->'pasajeros') ? (p->>'id')) as pasajeros,
       t.t->>'obs' as observaciones
from public.carcove_servicios s,
     jsonb_array_elements(s.datos->'trayectos') with ordinality as t(t, ord)
where s.datos->>'modalidad' = 'urbano'
order by s.numero desc, t.ord limit 100;

-- E) Consistencia: ids de pasajeros en trayectos que no existen en la lista del voucher → esperado: 0 filas.
select s.numero, t.ord as trayecto, pid
from public.carcove_servicios s,
     jsonb_array_elements(s.datos->'trayectos') with ordinality as t(t, ord),
     jsonb_array_elements_text(t.t->'pasajeros') as pid
where s.datos->>'modalidad' = 'urbano'
  and not exists (select 1 from jsonb_array_elements(s.datos->'pasajeros') p where p->>'id' = pid);

-- F) Prueba de extremo a extremo (como administrador, desde la app publicada):
--    1. Crear un voucher con «Servicios urbanos», 2+ trayectos y pasajeros distintos por trayecto.
--    2. Sincronizar, generar el enlace y abrirlo en una ventana privada: debe verse «Detalle de desplazamientos».
