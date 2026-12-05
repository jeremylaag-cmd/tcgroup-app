-- Ontslagen (5 december 2026)
--
-- Bram: "een knop dat ik bij een persoon daarop kan drukken: ontslagen. Dit betekent dat
-- ze van alle komende shifts worden afgehaald. En dat ze hun geld krijgen bij de laatste
-- betaalronde."
--
-- Besluiten:
--  * Uitbetaling: alles wat nog openstaat wordt betaald in de slotronde van de markt.
--  * De persoon houdt toegang tot de app voor facturen en profiel, verder niets.
--  * Shifts gaan er direct af, ook die van vandaag; wie ingeklokt is wordt uitgeklokt.
--
-- Het geld: de rekenregels (mcr_ronde_uitbetaling, facturen, borg, boetes) blijven
-- ongemoeid. De persoon maakt per ronde gewoon zijn factuur. In het betaalscherm van
-- Bram gaat een ontslagen persoon in de tussenrondes niet mee in het bankbestand; in de
-- slotronde staat hij onder "Nog niet betaald uit eerdere rondes" en gaat hij wel mee.

alter table public.gebruikers
  add column if not exists ontslagen_op   timestamptz,
  add column if not exists ontslagen_door uuid references public.gebruikers(id),
  add column if not exists ontslag_reden  text;

-- ── Ontslaan ────────────────────────────────────────────────────────
create or replace function public.mcr_ontslaan(p_id uuid, p_reden text default null)
returns table(naam text, shifts_weg integer, uitgeklokt boolean, slot_nummer integer, slot_betaaldatum date)
language plpgsql security definer set search_path = public as $$
declare
  g record; r record; s record;
  v_uid uuid := public.huidige_gebruiker();
  v_tz text; v_vandaag date; v_nu timestamptz := date_trunc('minute', now());
  v_min int; v_pauze int; v_weg int := 0; v_uit boolean := false;
begin
  if not public.is_beheerder() then
    raise exception 'Alleen een beheerder kan iemand ontslaan.' using errcode='P0002';
  end if;
  if p_id = v_uid then raise exception 'Je kunt jezelf niet ontslaan.' using errcode='P0002'; end if;
  select * into g from public.gebruikers x where x.id = p_id for update;
  if not found then raise exception 'Dat account bestaat niet.' using errcode='P0002'; end if;
  if not (g.vestiging = any(public.zichtbare_vestigingen())) then
    raise exception 'Dat account hoort niet bij de vestiging waar je nu naar kijkt.' using errcode='P0002';
  end if;
  if g.rol = 'beheerder' then raise exception 'Een beheerder kan hier niet ontslagen worden.' using errcode='P0002'; end if;
  if g.gearchiveerd_op is not null then raise exception 'Dit account staat al uit dienst.' using errcode='P0002'; end if;
  if g.ontslagen_op is not null then raise exception '% staat al op ontslagen.', g.naam using errcode='P0002'; end if;
  if coalesce(g.kraammanager,false) then
    raise exception 'Een kraammanager factureert niet via de app. Haal eerst de managerrol weg, of gebruik Weghalen.' using errcode='P0002';
  end if;
  select b.nummer, b.betaaldatum into s from public.betaalrondes b
   where b.vestiging = g.vestiging order by b.nummer desc limit 1;
  if not found then
    raise exception 'Ontslagen werkt alleen bij een markt met betaalrondes.' using errcode='P0002';
  end if;

  v_tz := coalesce((select v.tijdzone from public.vestigingen v where v.code = g.vestiging), 'Europe/London');
  v_vandaag := (now() at time zone v_tz)::date;

  -- Nog ingeklokt: nu uitklokken. Bram keurt de uren daarna gewoon goed (status wacht).
  for r in
    select u.id, u.ingeklokt_op, kl.datum, kl.vestiging kv
      from public.urenregistraties u join public.klussen kl on kl.id = u.klus_id
     where u.gebruiker_id = p_id and u.uitgeklokt_op is null
     for update of u
  loop
    if r.ingeklokt_op < now() - interval '16 hours' then
      -- Een oude, vergeten registratie: de gewone regel (eind van de dienst).
      perform public.mcr_vergeten_sluiten(r.id, 'app', null);
    else
      v_min := greatest(0, (extract(epoch from (v_nu - r.ingeklokt_op))/60)::int);
      v_pauze := 0;
      if public.mcr_pauze_actief(r.kv, r.datum) then
        perform public.mcr_pauze_sluit_lopend(r.id, v_nu);
        v_pauze := least(v_min, public.mcr_pauze_som(r.id));
      end if;
      update public.urenregistraties u
         set uitgeklokt_op = v_nu, pauze_minuten = v_pauze,
             totaal_minuten = greatest(0, v_min - v_pauze), status = 'wacht',
             uit_door = v_uid, uit_op = now(),
             notitie_beh = case when coalesce(u.notitie_beh,'') = '' then '' else u.notitie_beh || ' — ' end
                           || 'Clocked out when dismissed (' || to_char(v_nu at time zone v_tz, 'Dy FMDD Mon HH24:MI') || ').'
       where u.id = r.id;
    end if;
    v_uit := true;
  end loop;

  -- Van alle shifts vanaf vandaag af. Wat gewerkt is (een urenregistratie) blijft staan.
  delete from public.klus_aanmeldingen a using public.klussen kl
   where a.klus_id = kl.id and a.gebruiker_id = p_id and kl.datum >= v_vandaag;
  with weg as (
    delete from public.klus_gebruikers kg using public.klussen kl
     where kg.klus_id = kl.id and kg.gebruiker_id = p_id and kl.datum >= v_vandaag
       and not exists (select 1 from public.urenregistraties u
                        where u.klus_id = kl.id and u.gebruiker_id = p_id)
     returning 1)
  select count(*) into v_weg from weg;
  delete from public.beschikbaarheid b
   where b.gebruiker_id = p_id and coalesce(b.datum_eind, b.datum_start) >= v_vandaag;
  -- Geen rij meldingen "you were taken off a shift".
  delete from public.push_wachtrij w where w.gebruiker_id = p_id and w.verwerkt_op is null;

  update public.gebruikers
     set ontslagen_op = now(), ontslagen_door = v_uid,
         ontslag_reden = nullif(btrim(coalesce(p_reden,'')),'')
   where id = p_id;

  naam := g.naam; shifts_weg := v_weg; uitgeklokt := v_uit;
  slot_nummer := s.nummer; slot_betaaldatum := s.betaaldatum;
  return next;
end $$;

-- Terugdraaien: de persoon kan weer ingepland worden en wordt weer per ronde betaald.
-- De shifts komen niet vanzelf terug.
create or replace function public.mcr_ontslag_terug(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare g record;
begin
  if not public.is_beheerder() then
    raise exception 'Alleen een beheerder kan dit terugdraaien.' using errcode='P0002';
  end if;
  select * into g from public.gebruikers x where x.id = p_id for update;
  if not found or not (g.vestiging = any(public.zichtbare_vestigingen())) then
    raise exception 'Dat account bestaat niet.' using errcode='P0002';
  end if;
  if g.ontslagen_op is null then raise exception '% staat niet op ontslagen.', g.naam using errcode='P0002'; end if;
  update public.gebruikers set ontslagen_op = null, ontslagen_door = null, ontslag_reden = null where id = p_id;
end $$;

-- ── Bewaking: niet meer indelen, aanmelden of inklokken ──────────────
create or replace function public.mcr_ontslagen_bewaken()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_naam text; v_op timestamptz; v_datum date;
begin
  select g.naam, g.ontslagen_op into v_naam, v_op from public.gebruikers g
   where g.id = new.gebruiker_id and g.ontslagen_op is not null;
  if not found then return new; end if;
  -- Uren of diensten van voor het ontslag rechtzetten mag gewoon.
  if tg_table_name = 'urenregistraties' then
    if new.ingeklokt_op is not null and new.ingeklokt_op <= v_op then return new; end if;
    raise exception 'You can no longer clock in. Your account is only open for your invoices.' using errcode='P0002';
  end if;
  select kl.datum into v_datum from public.klussen kl where kl.id = new.klus_id;
  if v_datum is not null and v_datum < (v_op at time zone 'Europe/London')::date then return new; end if;
  raise exception '% no longer works here and cannot be put on a shift.', v_naam using errcode='P0002';
end $$;

drop trigger if exists ad_mcr_ontslagen on public.klus_gebruikers;
create trigger ad_mcr_ontslagen before insert on public.klus_gebruikers
  for each row execute function public.mcr_ontslagen_bewaken();
drop trigger if exists ad_mcr_ontslagen on public.klus_aanmeldingen;
create trigger ad_mcr_ontslagen before insert on public.klus_aanmeldingen
  for each row execute function public.mcr_ontslagen_bewaken();
drop trigger if exists ad_mcr_ontslagen on public.urenregistraties;
create trigger ad_mcr_ontslagen before insert on public.urenregistraties
  for each row execute function public.mcr_ontslagen_bewaken();

-- ── Lezen ───────────────────────────────────────────────────────────
-- Voor Bram: wie in deze markt op ontslagen staat, en wanneer de slotronde betaald wordt.
create or replace function public.mcr_ontslagen()
returns table(id uuid, naam text, ontslagen_op timestamptz, door text, reden text, slot_nummer integer, slot_betaaldatum date)
language sql stable security definer set search_path = public as $$
  select * from (
    select g.id, g.naam, g.ontslagen_op, d.naam, g.ontslag_reden, s.nummer, s.betaaldatum
      from public.gebruikers g
      left join public.gebruikers d on d.id = g.ontslagen_door
      left join lateral (select b.nummer, b.betaaldatum from public.betaalrondes b
                          where b.vestiging = g.vestiging order by b.nummer desc limit 1) s on true
     where g.ontslagen_op is not null
       and public.vest_ok(g.vestiging) and public.in_actieve_vestiging(g.vestiging)
     order by g.naam
  ) _r where public.mag_planbeheer()
$$;

-- Voor de persoon zelf: sta ik op ontslagen, en wanneer word ik betaald.
create or replace function public.mcr_mijn_ontslag()
returns table(ontslagen boolean, slot_nummer integer, slot_betaaldatum date)
language sql stable security definer set search_path = public as $$
  select g.ontslagen_op is not null, s.nummer, s.betaaldatum
    from public.gebruikers g
    left join lateral (select b.nummer, b.betaaldatum from public.betaalrondes b
                        where b.vestiging = g.vestiging order by b.nummer desc limit 1) s on true
   where g.id = public.huidige_gebruiker()
$$;

revoke all on function public.mcr_ontslaan(uuid, text), public.mcr_ontslag_terug(uuid),
  public.mcr_ontslagen(), public.mcr_mijn_ontslag(), public.mcr_ontslagen_bewaken() from public, anon;
grant execute on function public.mcr_ontslaan(uuid, text), public.mcr_ontslag_terug(uuid),
  public.mcr_ontslagen(), public.mcr_mijn_ontslag() to authenticated;

-- ════════════════════════════════════════════════════════════════════
-- Ombouw (5 december 2026, later op de dag): één verzamelfactuur
-- ════════════════════════════════════════════════════════════════════
-- Bram: "Bouw het maar om. Ik wil dat zij haar profiel kan zien. En een berichtje: je
-- factuur kun je vanaf 3 januari 15:00 downloaden en deze wordt de 4e betaald. Deze
-- factuur is dus een verzamelfactuur van al haar openstaande uren."
--
--  * Een ontslagen persoon kan geen factuur meer per ronde maken. In de slotronde maakt
--    hij één factuur met alle uren die nog op geen factuur staan, vanaf de dag voor de
--    betaaldatum van de slotronde om 15:00.
--  * In het betaalscherm tellen die uren mee in de slotronde (niet meer in de ronde van
--    de datum), zodat bruto, boetes, borg en vastzetten daar kloppen met de factuur.
--  * Een factuur die al gemaakt was voor het ontslag blijft bij zijn eigen ronde.

create or replace function public.mcr_slotronde_id(p_vestiging text)
returns uuid language sql stable security definer set search_path = public as $$
  select b.id from public.betaalrondes b where b.vestiging = p_vestiging order by b.nummer desc limit 1
$$;

-- Telt dit uur mee in de slotronde? Ja als de persoon ontslagen is en het uur nog op
-- geen factuur staat (of al op de verzamelfactuur van de slotronde).
create or replace function public.mcr_ontslag_naar_slot(p_gebruiker uuid, p_factuur uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.gebruikers g
     where g.id = p_gebruiker and g.ontslagen_op is not null
       and (p_factuur is null
            or exists (select 1 from public.facturen f
                        where f.id = p_factuur and f.ronde_id = public.mcr_slotronde_id(g.vestiging))))
$$;
revoke all on function public.mcr_slotronde_id(text), public.mcr_ontslag_naar_slot(uuid, uuid) from public, anon;
grant execute on function public.mcr_slotronde_id(text), public.mcr_ontslag_naar_slot(uuid, uuid) to authenticated, app_rpc;

-- Betaalscherm: de uren van een ontslagen persoon naar de slotronde.
do $$
declare v text := pg_get_functiondef('public.mcr_ronde_uitbetaling(uuid)'::regprocedure); n text;
begin
  n := regexp_replace(v,
    'from b\s+join public\.klussen kl on kl\.datum between b\.periode_van and b\.periode_tot\s+and kl\.kraam_id is not null and kl\.vestiging = b\.vestiging\s+join public\.urenregistraties ur on ur\.klus_id = kl\.id\s+group by ur\.gebruiker_id\s+\), vast as \(',
    $n$from (
        select ur0.* from b
          join public.klussen kl on kl.datum between b.periode_van and b.periode_tot
                                and kl.kraam_id is not null and kl.vestiging = b.vestiging
          join public.urenregistraties ur0 on ur0.klus_id = kl.id
         where not public.mcr_ontslag_naar_slot(ur0.gebruiker_id, ur0.factuur_id)
        union all
        select ur0.* from b
          join public.klussen kl on kl.datum <= b.periode_tot
                                and kl.kraam_id is not null and kl.vestiging = b.vestiging
          join public.urenregistraties ur0 on ur0.klus_id = kl.id
          join public.gebruikers og on og.id = ur0.gebruiker_id and og.ontslagen_op is not null
         where b.id = public.mcr_slotronde_id(b.vestiging)
           and public.mcr_ontslag_naar_slot(ur0.gebruiker_id, ur0.factuur_id)
      ) ur
     group by ur.gebruiker_id
  ), vast as ($n$);
  if n = v then raise exception 'mcr_ronde_uitbetaling: tekst niet gevonden'; end if;
  execute n;
end $$;

-- Factuur maken: ontslagen = alleen de verzamelfactuur in de slotronde, vanaf de dag
-- voor de betaaldatum 15:00.
select public._fn_vervang('public.mcr_factuur_maken(uuid)'::regprocedure,
  $o$  if v_b.periode_tot >= (now() at time zone public.mijn_tijdzone())::date then$o$,
  $n$  if v_g.ontslagen_op is not null
     and not exists (select 1 from public.facturen f0 where f0.gebruiker_id = v_uid and f0.ronde_id = p_ronde) then
    if p_ronde <> public.mcr_slotronde_id(v_g.vestiging)
       or (v_b.betaaldatum - 1) + time '15:00' > (now() at time zone public.mijn_tijdzone()) then
      raise exception 'Your invoice will be ready on %.',
        to_char(((select r.betaaldatum from public.betaalrondes r where r.id = public.mcr_slotronde_id(v_g.vestiging)) - 1) + time '15:00',
                'FMDD FMMonth "at" HH24:MI') using errcode='P0002';
    end if;
  elsif v_b.periode_tot >= (now() at time zone public.mijn_tijdzone())::date then$n$, false);
select public._fn_vervang('public.mcr_factuur_maken(uuid)'::regprocedure,
  $o$  if greatest((v_b.periode_tot + 1)::timestamp, (v_b.betaaldatum - 1) + time '15:00') > (now() at time zone public.mijn_tijdzone())$o$,
  $n$  if v_g.ontslagen_op is null and greatest((v_b.periode_tot + 1)::timestamp, (v_b.betaaldatum - 1) + time '15:00') > (now() at time zone public.mijn_tijdzone())$n$, false);
-- Een factuur van voor het ontslag blijft zoals hij is (niet opnieuw vullen met andere uren).
select public._fn_vervang('public.mcr_factuur_maken(uuid)'::regprocedure,
  $o$  if v_f.id is not null and v_f.ontvangen_op is not null then$o$,
  $n$  if v_f.id is not null and (v_f.ontvangen_op is not null
       or (v_g.ontslagen_op is not null and p_ronde <> public.mcr_slotronde_id(v_g.vestiging))) then$n$, false);

-- Voor de persoon zelf: wanneer de verzamelfactuur klaar is en wat erop komt.
-- (De eerste versie mcr_mijn_ontslag() blijft bestaan; de app gebruikt deze.)
create or replace function public.mcr_mijn_ontslag_info()
returns table(ontslagen boolean, slot_ronde_id uuid, slot_nummer integer, slot_betaaldatum date,
              klaar_op timestamp, klaar boolean, uren numeric, bedrag numeric, uren_wachtend numeric, factuur_id uuid)
language sql stable security definer set search_path = public as $$
  select g.ontslagen_op is not null, s.id, s.nummer, s.betaaldatum,
         (s.betaaldatum - 1) + time '15:00',
         (s.betaaldatum - 1) + time '15:00' <= (now() at time zone public.mijn_tijdzone()),
         coalesce((select round(sum(u.totaal_minuten)::numeric/60,2) from public.urenregistraties u
                     join public.klussen kl on kl.id = u.klus_id
                    where u.gebruiker_id = g.id and u.status = 'goedgekeurd' and kl.kraam_id is not null
                      and public.mcr_ontslag_naar_slot(g.id, u.factuur_id)),0),
         coalesce((select round(sum(u.totaal_minuten)::numeric/60*coalesce(g.uurloon,0),2) from public.urenregistraties u
                     join public.klussen kl on kl.id = u.klus_id
                    where u.gebruiker_id = g.id and u.status = 'goedgekeurd' and kl.kraam_id is not null
                      and public.mcr_ontslag_naar_slot(g.id, u.factuur_id)),0),
         coalesce((select round(sum(coalesce(u.totaal_minuten,0))::numeric/60,2) from public.urenregistraties u
                     join public.klussen kl on kl.id = u.klus_id
                    where u.gebruiker_id = g.id and u.status in ('lopend','wacht') and kl.kraam_id is not null),0),
         (select f.id from public.facturen f where f.gebruiker_id = g.id and f.ronde_id = s.id)
    from public.gebruikers g
    left join lateral (select b.id, b.nummer, b.betaaldatum from public.betaalrondes b
                        where b.vestiging = g.vestiging order by b.nummer desc limit 1) s on true
   where g.id = public.huidige_gebruiker()
$$;
revoke all on function public.mcr_mijn_ontslag_info() from public, anon;
grant execute on function public.mcr_mijn_ontslag_info() to authenticated;
