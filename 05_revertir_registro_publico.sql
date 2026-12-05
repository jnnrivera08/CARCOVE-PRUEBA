-- CARCOVE · 05 · Revertir. Elimina SOLO lo agregado por 05_registro_publico_servicios.sql.
-- Los servicios ya importados siguen en carcove_servicios (no se tocan).
-- ATENCIÓN: borra la bandeja, incluidos los registros de conductores que aún no se hayan importado.
drop function if exists public.carcove_servicio_publico_marcar(uuid, integer);
drop function if exists public.carcove_registrar_servicio_publico(jsonb);
drop function if exists public.carcove_pub_txt(text, integer);
drop table if exists public.carcove_servicios_publicos;
notify pgrst, 'reload schema';
