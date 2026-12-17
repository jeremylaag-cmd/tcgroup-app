-- Forecast volgens een patroon (17 december 2026).
-- Liverpool: vanaf 24 december is "vorige week" geen goede forecast meer, want na
-- kerst zakt de omzet in. Daarom vanaf die dag:
--   forecast = gemiddelde dagomzet van de kraam in de laatste 7 dagen met omzet
--              vóór 24 december  x  factor van die datum.
-- De factor is wat Manchester in 2025 op die datum deed (Albert Square + Cathedral
-- Gardens, de twee kramen die openbleven) gedeeld door hun gemiddelde dagomzet van
-- 15 t/m 21 december 2025 (£ 8.023). Zolang 23 december nog niet voorbij is, schuift
-- het gemiddelde mee met de laatste 7 dagen; daarna staat het vast.
-- Instelling: vestiging_instellingen, sleutel forecast_patroon (json: vanaf, dagen).
-- Zonder die instelling verandert er niets (Parijs, Manchester).

insert into public.vestiging_instellingen (vestiging, sleutel, waarde) values ('LPL', 'forecast_patroon',
 '{"vanaf":"2026-12-24","bron":"Manchester 2025, Albert Square + Cathedral Gardens, dagomzet gedeeld door het gemiddelde van 15-21 dec 2025","dagen":{"2026-12-24":0.2607,"2026-12-25":0,"2026-12-26":0.1519,"2026-12-27":0.2819,"2026-12-28":0.3182,"2026-12-29":0.2806,"2026-12-30":0.2677,"2026-12-31":0.5798,"2027-01-01":0.1099,"2027-01-02":0.1081,"2027-01-03":0.0374}}')
on conflict (vestiging, sleutel) do update set waarde = excluded.waarde;

create or replace function public.mcr_forecast_dag(p_kraam uuid, p_datum date, p_ingevuld numeric)
 returns numeric
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select case
    when coalesce((select i.waarde from public.vestiging_instellingen i
                    where i.vestiging = k.vestiging and i.sleutel = 'forecast_bron'), 'ingevuld') = 'vorige_week'
    then coalesce(
      -- Patroon: gemiddelde van de laatste 7 dagen met omzet vóór de startdatum, maal de factor van de dag.
      (select round(
                (p.pat->'dagen'->>p_datum::text)::numeric
                * (select avg(b.omzet) from (
                     select t.omzet from (
                       select d.datum,
                              coalesce((select sum(pd.omzet) from public.pin_dag pd where pd.kraam_id = k.id and pd.datum = d.datum), 0)
                            + coalesce((select r.omzet_contant from public.dagrapporten r where r.kraam_id = k.id and r.datum = d.datum), 0) as omzet
                         from generate_series(1, 28) n cross join lateral (select (p.pat->>'vanaf')::date - n as datum) d
                        where d.datum < (now() at time zone 'Europe/London')::date
                     ) t where t.omzet > 0 order by t.datum desc limit 7) b))
         from (select (select i.waarde from public.vestiging_instellingen i
                        where i.vestiging = k.vestiging and i.sleutel = 'forecast_patroon')::jsonb as pat) p
        where p.pat is not null and p_datum >= (p.pat->>'vanaf')::date and (p.pat->'dagen') ? p_datum::text),
      (
           select t.omzet from (
             select d.datum,
                    coalesce((select sum(pd.omzet) from public.pin_dag pd where pd.kraam_id = k.id and pd.datum = d.datum), 0)
                  + coalesce((select r.omzet_contant from public.dagrapporten r where r.kraam_id = k.id and r.datum = d.datum), 0) as omzet
               from generate_series(1, 8) n cross join lateral (select p_datum - 7 * n as datum) d
              where d.datum < (now() at time zone 'Europe/London')::date
           ) t where t.omzet > 0 order by t.datum desc limit 1), p_ingevuld)
    else p_ingevuld end
  from public.kramen k where k.id = p_kraam
$function$;
