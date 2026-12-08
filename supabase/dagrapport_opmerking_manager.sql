-- Het dagrapport dat de kraammanager bij Close the day schrijft komt ook in het veld
-- Opmerking van Brams Dagrapport (dagrapporten.opmerking), zodat het daar en in Cijfers staat.
-- Doorgevoerd op 8 december 2026 als migratie dagrapport_opmerking_van_manager.
-- dagrapporten is alleen voor Bram leesbaar (RLS), daarom eigenaar postgres.

create or replace function public.mcr_dagrapport_manager_tekst(p_kraam uuid, p_datum date, p_tekst text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v text := nullif(left(btrim(regexp_replace(coalesce(p_tekst,''), '[<>]', '', 'g')), 1500), '');
begin
  if v is null or p_kraam is null or p_datum is null then return; end if;
  insert into public.dagrapporten as d (kraam_id, datum, opmerking, bijgewerkt_door)
  values (p_kraam, p_datum, v, public.huidige_gebruiker())
  on conflict (kraam_id, datum) do update
     set opmerking = case when coalesce(btrim(d.opmerking),'') = '' then excluded.opmerking
                          when position(excluded.opmerking in d.opmerking) > 0 then d.opmerking
                          else d.opmerking || E'\n' || excluded.opmerking end,
         bijgewerkt_op = now();
end $$;
alter function public.mcr_dagrapport_manager_tekst(uuid, date, text) owner to postgres;
revoke all on function public.mcr_dagrapport_manager_tekst(uuid, date, text) from public, anon, authenticated;
grant execute on function public.mcr_dagrapport_manager_tekst(uuid, date, text) to app_rpc, service_role;

-- Daarnaast, met een gecontroleerde vervanging in de functies zoals ze in de database staan:
--  * mgr_dag_afsluiten roept mcr_dagrapport_manager_tekst aan (fout daarin houdt het afsluiten niet tegen);
--  * mcr_dagrapport_opslaan bewaart Opmerking tot 2000 tekens met regeleinden (was schoon_kort: 300 op één regel).
-- En eenmalig: de 14 bestaande managerrapporten zijn alsnog in Opmerking gezet.
