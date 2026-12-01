-- Close the day: voorraad als lijst met tellers (1 december 2026). Migratie
-- `dag_afsluiten_meer_voorraadregels`.
-- De app stuurt elk product met een aantal als "3× Nutella" in p_items; gas, aardbeien en
-- bananen houden hun eigen velden. De grens van 30 regels in mgr_dag_afsluiten gaat naar 60.
select public._fn_vervang('public.mgr_dag_afsluiten(uuid,date,boolean,boolean,boolean,text[],text,integer,integer,integer,jsonb,text)'::regprocedure,
  E'where btrim(x) <> '''' limit 30) y)', E'where btrim(x) <> '''' limit 60) y)');
