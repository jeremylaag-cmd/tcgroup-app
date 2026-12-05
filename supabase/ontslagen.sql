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
