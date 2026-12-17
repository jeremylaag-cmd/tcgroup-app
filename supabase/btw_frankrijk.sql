-- Kostenposten: Franse btw-tarieven erbij (5,5% en 10%; 20% bestond al).
-- Alleen de controle op het tarief in mcr_kosten_zetten2 wordt verruimd;
-- de rest van de functie, de eigenaar (app_rpc) en de rechten blijven gelijk.
-- Doorgevoerd op 17 december 2026 (migratie btw_frankrijk).
do $mig$
declare d text; n text;
begin
  select pg_get_functiondef('public.mcr_kosten_zetten2(uuid,date,uuid,text,text,numeric,text,text,text,numeric,text)'::regprocedure) into d;
  n := replace(d, 'p_btw_tarief not in (0,5,9,20,21)', 'p_btw_tarief not in (0,5,5.5,9,10,20,21)');
  if n = d then raise exception 'Regel met de btw-tarieven niet gevonden.'; end if;
  execute n;
end $mig$;
