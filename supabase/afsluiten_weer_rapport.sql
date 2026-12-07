-- Dagafsluiting: per markt in te stellen dat het weer en een dagrapport verplicht zijn
-- (vestiging_instellingen 'afsluiten_weer_rapport' = 'ja'). Gevraagd voor Liverpool en Parijs
-- (7 december 2026). Doorgevoerd als migratie afsluiten_weer_en_rapport_verplicht.
--
-- Het weer komt in dagrapporten.weer, hetzelfde veld als "Weer (ervaren)" in Brams dagrapport.
-- dagrapporten is alleen voor Bram leesbaar (RLS "omzet mcr alleen bram"); daarom zijn
-- mcr_dag_weer en mgr_dag_weer_zetten eigendom van postgres en doen ze zelf de controle.

create or replace function public.mcr_afsluiten_weer_verplicht(p_kraam uuid)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select coalesce((select i.waarde from public.vestiging_instellingen i join public.kramen k on k.vestiging = i.vestiging
                    where k.id = p_kraam and i.sleutel = 'afsluiten_weer_rapport'), 'nee') = 'ja'
$$;

create or replace function public.mcr_dag_weer(p_kraam uuid, p_datum date)
returns text language sql stable security definer set search_path to 'public' as $$
  select nullif(btrim(coalesce(dr.weer,'')),'') from public.dagrapporten dr where dr.kraam_id = p_kraam and dr.datum = p_datum
$$;

create or replace function public.mgr_dag_weer_zetten(p_kraam uuid, p_datum date, p_weer text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_weer text := nullif(btrim(coalesce(p_weer,'')),'');
begin
  if not public.mgr_kraam_ok(p_kraam) then
    raise exception 'You can only close your own stall.' using errcode='P0002';
  end if;
  if v_weer is null or v_weer not in ('Zon / droog','Bewolkt / droog','Lichte regen','Hele dag regen','Storm / harde wind','Sneeuw / ijzel') then
    raise exception 'Choose the weather.' using errcode='P0002';
  end if;
  if p_datum > (now() at time zone public.mkt_tz((select k.vestiging from public.kramen k where k.id = p_kraam)))::date then
    raise exception 'You can only close today or earlier.' using errcode='P0002';
  end if;
  if exists (select 1 from public.mcr_dagafsluiting a where a.kraam_id = p_kraam and a.datum = p_datum and a.afgesloten_op is not null) then
    raise exception 'This day is already closed.' using errcode='P0002';
  end if;
  insert into public.dagrapporten (kraam_id, datum, weer, bijgewerkt_door)
  values (p_kraam, p_datum, v_weer, public.huidige_gebruiker())
  on conflict (kraam_id, datum) do update set weer = excluded.weer, bijgewerkt_op = now(), bijgewerkt_door = excluded.bijgewerkt_door;
end $$;

-- Eigenaar postgres: als app_rpc zonder ingelogde gebruiker zijn kramen niet zichtbaar (RLS) en kwam er altijd nee uit.
alter function public.mcr_afsluiten_weer_verplicht(uuid) owner to postgres;
revoke all on function public.mcr_afsluiten_weer_verplicht(uuid) from public, anon, authenticated;
grant execute on function public.mcr_afsluiten_weer_verplicht(uuid) to app_rpc, service_role;
alter function public.mcr_dag_weer(uuid, date) owner to postgres;
revoke all on function public.mcr_dag_weer(uuid, date) from public, anon, authenticated;
grant execute on function public.mcr_dag_weer(uuid, date) to app_rpc, service_role;
alter function public.mgr_dag_weer_zetten(uuid, date, text) owner to postgres;
revoke all on function public.mgr_dag_weer_zetten(uuid, date, text) from public, anon;
grant execute on function public.mgr_dag_weer_zetten(uuid, date, text) to app_rpc, authenticated, service_role;

-- Bestaande functies, met een gecontroleerde vervanging in wat er in de database staat:
--  * mgr_afsluiting geeft 'weer_verplicht' en 'weer' mee;
--  * mgr_dag_afsluiten weigert zonder dagrapport of zonder weer als de markt dat vraagt.
do $$
declare d text; a text;
begin
  d := pg_get_functiondef('public.mgr_afsluiting(uuid,date)'::regprocedure);
  if position('weer_verplicht' in d) = 0 then
    a := '''vraag_fruit'', coalesce((select i.waarde';
    if position(a in d) = 0 then raise exception 'mgr_afsluiting: ankerpunt niet gevonden'; end if;
    execute replace(d, a, '''weer_verplicht'', public.mcr_afsluiten_weer_verplicht(p_kraam),
    ''weer'', public.mcr_dag_weer(p_kraam, p_datum),
    ' || a);
  end if;
  d := pg_get_functiondef('public.mgr_dag_afsluiten(uuid,date,boolean,boolean,boolean,text[],text,integer,integer,integer,jsonb,text)'::regprocedure);
  if position('mcr_afsluiten_weer_verplicht' in d) = 0 then
    a := E'    raise exception ''Turn the gas off before you close the day.'' using errcode=''P0002'';\n  end if;\n';
    if position(a in d) = 0 then raise exception 'mgr_dag_afsluiten: ankerpunt niet gevonden'; end if;
    execute replace(d, a, a || E'  if public.mcr_afsluiten_weer_verplicht(p_kraam) then\n    if nullif(btrim(coalesce(p_dagrapport,'''')),'''') is null then\n      raise exception ''Write a day report before you close the day.'' using errcode=''P0002'';\n    end if;\n    if public.mcr_dag_weer(p_kraam, p_datum) is null then\n      raise exception ''Choose the weather before you close the day. If you do not see the weather question, close the app and open it again.'' using errcode=''P0002'';\n    end if;\n  end if;\n');
  end if;
end $$;

-- Aanzetten (pas nadat de app met de weervraag voor iedereen live staat):
-- insert into public.vestiging_instellingen (vestiging, sleutel, waarde, omschrijving)
-- select v, 'afsluiten_weer_rapport', 'ja', 'Bij het afsluiten van de dag zijn het weer en een dagrapport verplicht.'
--   from unnest(array['LPL','PAR']) v on conflict (vestiging, sleutel) do update set waarde = excluded.waarde;
