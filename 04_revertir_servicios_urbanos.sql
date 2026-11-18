-- CARCOVE · 04 · Revertir. Elimina SOLO la función agregada por 04_servicios_urbanos.sql.
-- No toca vouchers: los trayectos y pasajeros siguen guardados en carcove_servicios.datos.
drop function if exists public.carcove_voucher_publico_trayectos(text);
notify pgrst, 'reload schema';
