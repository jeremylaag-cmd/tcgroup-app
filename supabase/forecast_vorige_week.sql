-- Forecast per markt: ingevuld (zoals Manchester) of 'wat de kraam vorige week deed'. 1 december 2026.
-- Toegepast als migratie `forecast_vorige_week`.
--
-- Instelling forecast_bron in vestiging_instellingen: 'vorige_week' voor Liverpool en Parijs;
-- geen instelling = 'ingevuld' (de forecast uit het dagrapport, zoals Manchester).
-- Vorige week = de omzet (pin + contant) van dezelfde weekdag een week eerder; is die dag
-- er niet (dicht, of nog niet geweest), dan de laatste zelfde weekdag daarvoor met omzet.
-- De lopende dag telt niet mee. Is er nog geen eerdere dag, dan geldt de ingevulde forecast.
--
-- Voor de editie van 2027 is het idee: omzet van de vorige editie plus een percentage.
-- Dat wordt dan een derde waarde van forecast_bron; nog niet gebouwd.
create or replace function public.mcr_forecast_dag(p_kraam uuid, p_datum date, p_ingevuld numeric)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select case
    when coalesce((select i.waarde from public.vestiging_instellingen i
                    where i.vestiging = k.vestiging and i.sleutel = 'forecast_bron'), 'ingevuld') = 'vorige_week'
    then coalesce((
           select t.omzet from (
             select d.datum,
                    coalesce((select sum(pd.omzet) from public.pin_dag pd where pd.kraam_id = k.id and pd.datum = d.datum), 0)
                  + coalesce((select r.omzet_contant from public.dagrapporten r where r.kraam_id = k.id and r.datum = d.datum), 0) as omzet
               from generate_series(1, 8) n cross join lateral (select p_datum - 7 * n as datum) d
              where d.datum < (now() at time zone 'Europe/London')::date
           ) t where t.omzet > 0 order by t.datum desc limit 1), p_ingevuld)
    else p_ingevuld end
  from public.kramen k where k.id = p_kraam
$$;
revoke all on function public.mcr_forecast_dag(uuid,date,numeric) from public, anon, authenticated;
grant execute on function public.mcr_forecast_dag(uuid,date,numeric) to app_rpc, service_role;

insert into public.vestiging_instellingen (vestiging, sleutel, waarde, omschrijving) values
  ('LPL', 'forecast_bron', 'vorige_week', 'Forecast: ingevuld of vorige_week (omzet van dezelfde weekdag een week eerder)'),
  ('PAR', 'forecast_bron', 'vorige_week', 'Forecast: ingevuld of vorige_week (omzet van dezelfde weekdag een week eerder)')
on conflict (vestiging, sleutel) do update set waarde = excluded.waarde, omschrijving = excluded.omschrijving, bijgewerkt_op = now();

-- mcr_dagrapport (en daarmee mcr_cijfers en mcr_dagtotalen) en mcr_plan_loon lezen de forecast via de functie.
select public._fn_vervang('public.mcr_dagrapport(date,date,uuid)'::regprocedure,
  E'         r.forecast,\n', E'         public.mcr_forecast_dag(g.kid, g.dag, r.forecast),\n');
select public._fn_vervang('public.mcr_plan_loon(date,date)'::regprocedure,
  E'''forecast'', r.forecast,', E'''forecast'', public.mcr_forecast_dag(d.kid, d.datum, r.forecast),');
