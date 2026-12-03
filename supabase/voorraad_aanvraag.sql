-- Voorraad aanvragen, leveren en exporteren (3 december 2026). Migratie `voorraad_aanvraag`.
--
-- Was: de voorraad zat in de dagafsluiting (mcr_dagafsluiting.voorraad e.d.) en Bram zag
-- hem pas als de dag dicht was; hij kon alleen "Geregeld" aantikken.
-- Is:  de manager verstuurt de voorraad los, vanaf 17:00, als eerste stap van Close the
--      day, met "morgen per se nodig" of "kan wachten". Bram krijgt direct een melding en
--      geeft aan wat hij geleverd heeft: alles, deels (per product) of niets. Alles wordt
--      per product bewaard en is te exporteren.
--
-- Overgang: de oude app-versie stuurt de voorraad nog mee bij het afsluiten. Dat blijft
-- werken; mgr_dag_afsluiten zet het dan zelf als aanvraag in de nieuwe tabellen
-- (mcr_vr_uit_afsluiting). De oude functies (mcr_voorraad_lijst, mgr_voorraad_status,
-- mcr_voorraad_zetten) blijven bestaan voor die versie.

create table if not exists public.mcr_voorraad_aanvraag (
  id             uuid primary key default gen_random_uuid(),
  vestiging      text not null references public.vestigingen(code),
  kraam_id       uuid not null references public.kramen(id) on delete cascade,
  datum          date not null,
  niets_nodig    boolean not null default false,
  spoed          boolean,              -- true = morgen per se nodig; null = onbekend (oude aanvraag) of niets nodig
  tekst          text,                 -- vrij veld (Custom)
  verstuurd_door uuid references public.gebruikers(id) on delete set null,
  verstuurd_op   timestamptz not null default now(),
  gewijzigd_op   timestamptz,
  uitkomst       text check (uitkomst in ('alles','deels','niets')),
  uitkomst_door  uuid references public.gebruikers(id) on delete set null,
  uitkomst_op    timestamptz,
  reden          text,
  notitie        text,
  notitie_op     timestamptz,
  bron           text not null default 'app' check (bron in ('app','afsluiting','oud')),
  unique (kraam_id, datum)
);
create table if not exists public.mcr_voorraad_regel (
  id          uuid primary key default gen_random_uuid(),
  aanvraag_id uuid not null references public.mcr_voorraad_aanvraag(id) on delete cascade,
  sleutel     text,
  naam        text not null,
  gevraagd    integer,                 -- null bij oude aanvragen zonder aantal
  geleverd    integer,
  volgorde    integer not null default 0,
  unique (aanvraag_id, naam)
);
create index if not exists mcr_voorraad_aanvraag_open on public.mcr_voorraad_aanvraag (vestiging, datum) where uitkomst is null;

revoke all on public.mcr_voorraad_aanvraag, public.mcr_voorraad_regel from public, anon, authenticated;
grant select, insert, update, delete on public.mcr_voorraad_aanvraag, public.mcr_voorraad_regel to app_rpc, service_role;
alter table public.mcr_voorraad_aanvraag enable row level security;
alter table public.mcr_voorraad_regel enable row level security;
drop policy if exists "rpc mcr_voorraad_aanvraag" on public.mcr_voorraad_aanvraag;
create policy "rpc mcr_voorraad_aanvraag" on public.mcr_voorraad_aanvraag for all to app_rpc using (true) with check (true);
drop policy if exists "rpc mcr_voorraad_regel" on public.mcr_voorraad_regel;
create policy "rpc mcr_voorraad_regel" on public.mcr_voorraad_regel for all to app_rpc using (true) with check (true);

-- ── Hulpfuncties (eigenaar postgres: lezen op id, onafhankelijk van wie er is ingelogd) ──

create or replace function public.mcr_vr_tekst(p_id uuid)
returns text language sql stable security definer set search_path to 'public' as $$
  select nullif(concat_ws(', ',
           (select string_agg(case when r.gevraagd is not null then r.gevraagd || '× ' else '' end || r.naam, ', ' order by r.volgorde, r.naam)
              from public.mcr_voorraad_regel r where r.aanvraag_id = v.id),
           nullif(v.tekst, '')), '')
    from public.mcr_voorraad_aanvraag v where v.id = p_id
$$;

create or replace function public.mcr_vr_json(p_id uuid)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('id', v.id, 'datum', v.datum, 'kraam_id', v.kraam_id, 'kraam', k.naam,
    'kleur', coalesce(k.kleur,'#6B6A66'), 'door', d.naam, 'verstuurd_op', v.verstuurd_op, 'gewijzigd_op', v.gewijzigd_op,
    'spoed', v.spoed, 'niets_nodig', v.niets_nodig, 'tekst', v.tekst,
    'uitkomst', v.uitkomst, 'uitkomst_door', ud.naam, 'uitkomst_op', v.uitkomst_op, 'reden', v.reden, 'notitie', v.notitie,
    'regels', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'sleutel', r.sleutel, 'naam', r.naam,
                                 'gevraagd', r.gevraagd, 'geleverd', r.geleverd) order by r.volgorde, r.naam)
                          from public.mcr_voorraad_regel r where r.aanvraag_id = v.id), '[]'::jsonb))
    from public.mcr_voorraad_aanvraag v
    join public.kramen k on k.id = v.kraam_id
    left join public.gebruikers d on d.id = v.verstuurd_door
    left join public.gebruikers ud on ud.id = v.uitkomst_door
   where v.id = p_id
$$;

-- Melding naar beheerders en planners van de markt, direct bij versturen of wijzigen.
create or replace function public.mcr_vr_melden(p_id uuid, p_gewijzigd boolean)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v public.mcr_voorraad_aanvraag; v_kraam text; v_door text; v_klus uuid; v_tekst text;
begin
  select * into v from public.mcr_voorraad_aanvraag where id = p_id;
  if not found or v.niets_nodig then return; end if;
  select k.naam into v_kraam from public.kramen k where k.id = v.kraam_id;
  select g.naam into v_door from public.gebruikers g where g.id = v.verstuurd_door;
  select kl.id into v_klus from public.klussen kl where kl.kraam_id = v.kraam_id and kl.datum = v.datum limit 1;
  v_tekst := coalesce(public.mcr_vr_tekst(p_id), '');
  insert into public.push_wachtrij (gebruiker_id, soort, klus_id, regel)
  select b.id, 'mcr_voorraad', v_klus,
         v_kraam || coalesce(' (' || v_door || ')', '') || ' · '
         || case when coalesce(v.spoed,false) then case when t.tl = 'nl' then 'MORGEN NODIG' else 'NEEDED TOMORROW' end
                 else case when t.tl = 'nl' then 'kan wachten' else 'can wait' end end
         || case when p_gewijzigd then case when t.tl = 'nl' then ' · gewijzigd' else ' · changed' end else '' end
         || ': ' || v_tekst
    from public.gebruikers b
    cross join lateral (select coalesce(b.taal, (select x.taal from public.vestigingen x where x.code = b.vestiging), 'en') tl) t
   where b.gearchiveerd_op is null
     and ((b.rol = 'beheerder' and (coalesce(b.alle_vestigingen,false) or b.vestiging = v.vestiging))
          or (b.plant_vestiging = v.vestiging and coalesce(b.goedgekeurd,false)));
end $$;

-- Een dagafsluiting uit de oude app (voorraad zat in het afsluiten) als aanvraag vastleggen.
-- Doet niets als er voor die kraam en dag al een aanvraag is.
create or replace function public.mcr_vr_uit_afsluiting(p_afsluiting uuid, p_bron text default 'afsluiting')
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare a public.mcr_dagafsluiting; v_id uuid; x text; m text[]; n int := 0;
begin
  select * into a from public.mcr_dagafsluiting where id = p_afsluiting and afgesloten_op is not null;
  if not found then return null; end if;
  if exists (select 1 from public.mcr_voorraad_aanvraag v where v.kraam_id = a.kraam_id and v.datum = a.datum) then return null; end if;
  insert into public.mcr_voorraad_aanvraag (vestiging, kraam_id, datum, niets_nodig, spoed, tekst, verstuurd_door, verstuurd_op,
                                            uitkomst, uitkomst_door, uitkomst_op, notitie, notitie_op, bron)
  values (a.vestiging, a.kraam_id, a.datum, not coalesce(a.voorraad_nodig,false), null, nullif(a.voorraad_tekst,''),
          a.afgesloten_door, a.afgesloten_op,
          case when a.geregeld_op is not null and coalesce(a.voorraad_nodig,false) then 'alles' end,
          case when coalesce(a.voorraad_nodig,false) then a.geregeld_door end,
          case when coalesce(a.voorraad_nodig,false) then a.geregeld_op end,
          a.voorraad_notitie, a.notitie_op, p_bron)
  returning id into v_id;
  if coalesce(a.gas_flessen,0) > 0 then
    n := n + 1; insert into public.mcr_voorraad_regel (aanvraag_id, sleutel, naam, gevraagd, volgorde) values (v_id, 'gas', 'Gas', a.gas_flessen, n) on conflict do nothing;
  end if;
  if coalesce(a.aardbeien,0) > 0 then
    n := n + 1; insert into public.mcr_voorraad_regel (aanvraag_id, sleutel, naam, gevraagd, volgorde) values (v_id, 'aard', 'Strawberry', a.aardbeien, n) on conflict do nothing;
  end if;
  if coalesce(a.bananen,0) > 0 then
    n := n + 1; insert into public.mcr_voorraad_regel (aanvraag_id, sleutel, naam, gevraagd, volgorde) values (v_id, 'ban', 'Banana', a.bananen, n) on conflict do nothing;
  end if;
  foreach x in array coalesce(a.voorraad, '{}') loop
    n := n + 1;
    m := regexp_match(x, '^(\d{1,2})×\s*(.+)$');
    if m is not null then
      insert into public.mcr_voorraad_regel (aanvraag_id, naam, gevraagd, volgorde) values (v_id, btrim(m[2]), m[1]::int, n) on conflict do nothing;
    else
      insert into public.mcr_voorraad_regel (aanvraag_id, naam, gevraagd, volgorde) values (v_id, btrim(x), null, n) on conflict do nothing;
    end if;
  end loop;
  if a.geregeld_op is not null then
    update public.mcr_voorraad_regel set geleverd = gevraagd where aanvraag_id = v_id;
  end if;
  return v_id;
end $$;

-- "Geregeld" uit de oude app doorzetten naar de aanvraag (alleen aanvragen die uit een afsluiting komen).
create or replace function public.mcr_vr_van_geregeld(p_afsluiting uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
declare a public.mcr_dagafsluiting; v_id uuid;
begin
  select * into a from public.mcr_dagafsluiting where id = p_afsluiting;
  if not found then return; end if;
  select v.id into v_id from public.mcr_voorraad_aanvraag v
   where v.kraam_id = a.kraam_id and v.datum = a.datum and v.bron in ('afsluiting','oud') and not v.niets_nodig;
  if v_id is null then return; end if;
  update public.mcr_voorraad_aanvraag
     set uitkomst = case when a.geregeld_op is not null then 'alles' end,
         uitkomst_door = a.geregeld_door, uitkomst_op = a.geregeld_op,
         notitie = a.voorraad_notitie, notitie_op = a.notitie_op
   where id = v_id;
  update public.mcr_voorraad_regel set geleverd = case when a.geregeld_op is not null then gevraagd end where aanvraag_id = v_id;
exception when others then
  raise warning 'mcr_vr_van_geregeld: %', sqlerrm;
end $$;

-- ── Kraammanager ─────────────────────────────────────────────────────────────

-- Wat er voor deze kraam en dag is verstuurd, en of versturen al kan (vanaf 17:00 op de dag zelf).
create or replace function public.mgr_vr_dag(p_kraam uuid, p_datum date)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare v_vest text; v_nu timestamp; v_id uuid;
begin
  if not public.mgr_kraam_ok(p_kraam) then return null; end if;
  select k.vestiging into v_vest from public.kramen k where k.id = p_kraam;
  v_nu := now() at time zone public.mkt_tz(v_vest);
  select v.id into v_id from public.mcr_voorraad_aanvraag v where v.kraam_id = p_kraam and v.datum = p_datum;
  return jsonb_build_object(
    'vanaf', '17:00',
    'open', p_datum < v_nu::date or (p_datum = v_nu::date and v_nu::time >= time '17:00'),
    'aanvraag', case when v_id is not null then public.mcr_vr_json(v_id) end);
end $$;

-- p_regels: [{"sleutel":"mix","naam":"Mix","aantal":3}, ...]. Leeg en geen tekst = niets nodig.
create or replace function public.mgr_vr_versturen(p_kraam uuid, p_datum date, p_spoed boolean, p_regels jsonb, p_tekst text default null)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare v_uid uuid := public.huidige_gebruiker(); v_vest text; v_nu timestamp; v_id uuid; v_oud public.mcr_voorraad_aanvraag;
        v_tekst text := nullif(left(btrim(coalesce(p_tekst,'')),300),''); v_n int; v_niets boolean; r jsonb; i int := 0; v_naam text; v_aantal int;
begin
  if not public.mgr_kraam_ok(p_kraam) then
    raise exception 'You can only send stock for your own stall.' using errcode='P0002';
  end if;
  select k.vestiging into v_vest from public.kramen k where k.id = p_kraam;
  v_nu := now() at time zone public.mkt_tz(v_vest);
  if p_datum is null or p_datum > v_nu::date then
    raise exception 'You can only send stock for today or earlier.' using errcode='P0002';
  end if;
  if p_datum = v_nu::date and v_nu::time < time '17:00' then
    raise exception 'Stock can be sent from 17:00.' using errcode='P0002';
  end if;
  if jsonb_typeof(coalesce(p_regels,'[]'::jsonb)) <> 'array' then
    raise exception 'The stock list is not valid.' using errcode='P0002';
  end if;
  select count(*) into v_n from jsonb_array_elements(coalesce(p_regels,'[]'::jsonb)) e
   where coalesce(nullif(e->>'aantal','')::int,0) > 0 and btrim(coalesce(e->>'naam','')) <> '';
  if v_n > 60 then raise exception 'That is too many products.' using errcode='P0002'; end if;
  v_niets := v_n = 0 and v_tekst is null;
  if not v_niets and p_spoed is null then
    raise exception 'Choose: needed tomorrow, or it can wait.' using errcode='P0002';
  end if;

  select * into v_oud from public.mcr_voorraad_aanvraag v where v.kraam_id = p_kraam and v.datum = p_datum;
  if v_oud.id is not null and v_oud.uitkomst is not null then
    raise exception 'Bram has already dealt with this request. Message him if something changed.' using errcode='P0002';
  end if;

  if v_oud.id is null then
    insert into public.mcr_voorraad_aanvraag (vestiging, kraam_id, datum, niets_nodig, spoed, tekst, verstuurd_door, bron)
    values (v_vest, p_kraam, p_datum, v_niets, case when v_niets then null else p_spoed end, v_tekst, v_uid, 'app')
    returning id into v_id;
  else
    v_id := v_oud.id;
    update public.mcr_voorraad_aanvraag
       set niets_nodig = v_niets, spoed = case when v_niets then null else p_spoed end, tekst = v_tekst,
           verstuurd_door = v_uid, gewijzigd_op = now(), bron = 'app'
     where id = v_id;
    delete from public.mcr_voorraad_regel where aanvraag_id = v_id;
  end if;

  for r in select * from jsonb_array_elements(coalesce(p_regels,'[]'::jsonb)) loop
    v_naam := left(btrim(coalesce(r->>'naam','')),40);
    v_aantal := coalesce(nullif(r->>'aantal','')::int,0);
    if v_naam = '' or v_aantal <= 0 then continue; end if;
    if v_aantal > 99 then raise exception 'That number is too high. Check it again.' using errcode='P0002'; end if;
    i := i + 1;
    insert into public.mcr_voorraad_regel (aanvraag_id, sleutel, naam, gevraagd, volgorde)
    values (v_id, nullif(left(btrim(coalesce(r->>'sleutel','')),30),''), v_naam, v_aantal, i)
    on conflict (aanvraag_id, naam) do update set gevraagd = excluded.gevraagd;
  end loop;

  perform public.mcr_vr_melden(v_id, v_oud.id is not null);
  return v_id;
end $$;

-- Wat de manager de afgelopen week heeft gevraagd en wat ermee is gedaan.
create or replace function public.mgr_vr_status()
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(public.mcr_vr_json(v.id) order by v.datum desc), '[]'::jsonb)
    from public.mcr_voorraad_aanvraag v
   where not v.niets_nodig and v.datum >= current_date - 7 and public.mgr_kraam_ok(v.kraam_id)
$$;

-- ── Beheer (Bram) ────────────────────────────────────────────────────────────

create or replace function public.mcr_vr_lijst()
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select case when not public.mag_planbeheer() then '{"open":[],"klaar":[],"vandaag":[]}'::jsonb else jsonb_build_object(
    'open', coalesce((select jsonb_agg(public.mcr_vr_json(v.id) order by coalesce(v.spoed,false) desc, v.datum, k.volgorde, k.naam)
               from public.mcr_voorraad_aanvraag v join public.kramen k on k.id = v.kraam_id
              where not v.niets_nodig and v.uitkomst is null and v.datum >= current_date - 30
                and public.vest_ok(v.vestiging) and public.in_actieve_vestiging(v.vestiging)), '[]'::jsonb),
    'klaar', coalesce((select jsonb_agg(public.mcr_vr_json(v.id) order by v.uitkomst_op desc)
               from public.mcr_voorraad_aanvraag v
              where not v.niets_nodig and v.uitkomst is not null and v.uitkomst_op >= now() - interval '7 days'
                and public.vest_ok(v.vestiging) and public.in_actieve_vestiging(v.vestiging)), '[]'::jsonb),
    'vandaag', coalesce((select jsonb_agg(jsonb_build_object('kraam', k.naam, 'kleur', coalesce(k.kleur,'#6B6A66'),
                        'status', case when v.id is null then 'nog_niet' when v.niets_nodig then 'niets' else 'verstuurd' end,
                        'op', v.verstuurd_op, 'door', d.naam) order by k.volgorde, k.naam)
               from public.kramen k
               join public.klussen kl on kl.kraam_id = k.id and kl.datum = (now() at time zone public.mkt_tz(k.vestiging))::date
               left join public.kraam_uitzonderingen u on u.kraam_id = k.id and u.datum = kl.datum
               left join public.mcr_voorraad_aanvraag v on v.kraam_id = k.id and v.datum = kl.datum
               left join public.gebruikers d on d.id = v.verstuurd_door
              where k.actief and not coalesce(u.dicht,false) and kl.datum between k.seizoen_start and k.seizoen_eind
                and public.vest_ok(k.vestiging) and public.in_actieve_vestiging(k.vestiging)), '[]'::jsonb)) end
$$;

-- Wat er geleverd is. p_uitkomst: alles | deels | niets | null (terugzetten).
-- p_geleverd bij deels: {"<regel-id>": aantal, ...}. Een uitkomst sluit de aanvraag af.
create or replace function public.mcr_vr_uitkomst(p_id uuid, p_uitkomst text, p_geleverd jsonb default null, p_reden text default null)
returns text language plpgsql security definer set search_path to 'public' as $$
declare v public.mcr_voorraad_aanvraag; v_uit text := p_uitkomst; v_alles boolean; v_niets boolean;
begin
  select * into v from public.mcr_voorraad_aanvraag where id = p_id;
  if v.id is null or not public.mag_planbeheer() or not public.vest_ok(v.vestiging) or not public.in_actieve_vestiging(v.vestiging) then
    raise exception 'Je kunt deze aanvraag niet wijzigen.' using errcode='P0002';
  end if;
  if v_uit is not null and v_uit not in ('alles','deels','niets') then
    raise exception 'Kies alles, deels of niets.' using errcode='P0002';
  end if;
  if v_uit is null then
    update public.mcr_voorraad_regel set geleverd = null where aanvraag_id = p_id;
    update public.mcr_voorraad_aanvraag set uitkomst = null, uitkomst_door = null, uitkomst_op = null, reden = null where id = p_id;
    update public.mcr_dagafsluiting a set geregeld_op = null, geregeld_door = null
     where a.kraam_id = v.kraam_id and a.datum = v.datum and a.voorraad_nodig;
    return null;
  end if;
  if v_uit = 'alles' then
    update public.mcr_voorraad_regel set geleverd = gevraagd where aanvraag_id = p_id;
  elsif v_uit = 'niets' then
    update public.mcr_voorraad_regel set geleverd = 0 where aanvraag_id = p_id;
  else
    if jsonb_typeof(coalesce(p_geleverd,'null'::jsonb)) <> 'object' then
      raise exception 'Geef per product aan wat er geleverd is.' using errcode='P0002';
    end if;
    update public.mcr_voorraad_regel r
       set geleverd = greatest(0, least(99, coalesce(nullif(p_geleverd->>(r.id::text),'')::int, 0)))
     where r.aanvraag_id = p_id;
    select coalesce(bool_and(r.geleverd >= coalesce(r.gevraagd, 1)), false), coalesce(bool_and(r.geleverd = 0), true)
      into v_alles, v_niets from public.mcr_voorraad_regel r where r.aanvraag_id = p_id;
    if v_alles and nullif(v.tekst,'') is null then v_uit := 'alles'; elsif v_niets then v_uit := 'niets'; end if;
  end if;
  update public.mcr_voorraad_aanvraag
     set uitkomst = v_uit, uitkomst_door = public.huidige_gebruiker(), uitkomst_op = now(),
         reden = case when v_uit = 'alles' then null else nullif(left(btrim(coalesce(p_reden,'')),300),'') end
   where id = p_id;
  -- Voor de oude app-versie bij de managers: daar leest "Stock you asked for" de dagafsluiting.
  update public.mcr_dagafsluiting a
     set geregeld_op = now(), geregeld_door = public.huidige_gebruiker(),
         voorraad_notitie = case when v_uit in ('deels','niets') and nullif(a.voorraad_notitie,'') is null
                                 then left(case v_uit when 'deels' then 'Partly delivered' else 'Not delivered' end
                                           || coalesce(': ' || nullif(btrim(coalesce(p_reden,'')),''), ''), 300)
                                 else a.voorraad_notitie end
   where a.kraam_id = v.kraam_id and a.datum = v.datum and a.voorraad_nodig;
  return v_uit;
end $$;

create or replace function public.mcr_vr_notitie(p_id uuid, p_notitie text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_vest text;
begin
  select v.vestiging into v_vest from public.mcr_voorraad_aanvraag v where v.id = p_id;
  if v_vest is null or not public.mag_planbeheer() or not public.vest_ok(v_vest) or not public.in_actieve_vestiging(v_vest) then
    raise exception 'Je kunt deze aanvraag niet wijzigen.' using errcode='P0002';
  end if;
  update public.mcr_voorraad_aanvraag set notitie = nullif(left(btrim(coalesce(p_notitie,'')),300),''), notitie_op = now() where id = p_id;
  update public.mcr_dagafsluiting a set voorraad_notitie = nullif(left(btrim(coalesce(p_notitie,'')),300),''), notitie_op = now()
    from public.mcr_voorraad_aanvraag v
   where v.id = p_id and a.kraam_id = v.kraam_id and a.datum = v.datum and a.voorraad_nodig;
end $$;

-- Export: één regel per product per aanvraag (en één regel voor het vrije veld, of voor "niets nodig").
create or replace function public.mcr_vr_export(p_van date default null, p_tot date default null)
returns table(datum date, kraam text, manager text, verstuurd_op timestamptz, morgen_nodig boolean, product text,
              gevraagd integer, geleverd integer, uitkomst text, afgehandeld_door text, afgehandeld_op timestamptz,
              reden text, notitie text)
language sql stable security definer set search_path to 'public' as $$ select * from (
  select v.datum, k.naam, d.naam, v.verstuurd_op, v.spoed, x.product, x.gevraagd, x.geleverd,
         v.uitkomst, ud.naam, v.uitkomst_op, v.reden, v.notitie
    from public.mcr_voorraad_aanvraag v
    join public.kramen k on k.id = v.kraam_id
    left join public.gebruikers d on d.id = v.verstuurd_door
    left join public.gebruikers ud on ud.id = v.uitkomst_door
    cross join lateral (
      select r.naam as product, r.gevraagd, r.geleverd, r.volgorde from public.mcr_voorraad_regel r where r.aanvraag_id = v.id
      union all select 'Custom: ' || v.tekst, null, null, 9998 where nullif(v.tekst,'') is not null
      union all select '(niets nodig)', null, null, 9999 where v.niets_nodig
    ) x
   where (p_van is null or v.datum >= p_van) and (p_tot is null or v.datum <= p_tot)
     and public.vest_ok(v.vestiging) and public.in_actieve_vestiging(v.vestiging)
   order by v.datum, k.volgorde, k.naam, x.volgorde, x.product
 ) _r where public.mag_planbeheer() $$;

do $$
declare f text;
begin
  foreach f in array array['public.mgr_vr_dag(uuid,date)', 'public.mgr_vr_versturen(uuid,date,boolean,jsonb,text)', 'public.mgr_vr_status()',
    'public.mcr_vr_lijst()', 'public.mcr_vr_uitkomst(uuid,text,jsonb,text)', 'public.mcr_vr_notitie(uuid,text)', 'public.mcr_vr_export(date,date)'] loop
    execute format('alter function %s owner to app_rpc', f);
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to app_rpc, authenticated, service_role', f);
  end loop;
  foreach f in array array['public.mcr_vr_tekst(uuid)', 'public.mcr_vr_json(uuid)', 'public.mcr_vr_melden(uuid,boolean)',
    'public.mcr_vr_uit_afsluiting(uuid,text)', 'public.mcr_vr_van_geregeld(uuid)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to app_rpc, service_role', f);
  end loop;
end $$;

-- ── Ochtendmelding: open aanvragen uit de nieuwe tabellen ────────────────────
create or replace function public.mcr_voorraad_ochtend()
returns integer language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  insert into public.push_wachtrij (gebruiker_id, soort, regel)
  select b.id, 'mcr_voorraad',
         string_agg(k.naam || ': ' || case when coalesce(v.spoed,false) then case when t.tl = 'nl' then 'VANDAAG NODIG · ' else 'NEEDED TODAY · ' end else '' end
                    || coalesce(public.mcr_vr_tekst(v.id),''), E'\n' order by coalesce(v.spoed,false) desc, k.volgorde, k.naam, v.datum)
    from public.mcr_voorraad_aanvraag v
    join public.kramen k on k.id = v.kraam_id
    join public.gebruikers b on b.gearchiveerd_op is null and b.push_token is not null
         and ((b.rol = 'beheerder' and (coalesce(b.alle_vestigingen,false) or b.vestiging = v.vestiging))
              or (b.plant_vestiging = v.vestiging and coalesce(b.goedgekeurd,false)))
    cross join lateral (select coalesce(b.taal, (select x.taal from public.vestigingen x where x.code = b.vestiging), 'en') tl) t
   where not v.niets_nodig and v.uitkomst is null and v.datum >= current_date - 3
     and not exists (select 1 from public.push_wachtrij w where w.soort = 'mcr_voorraad' and w.gebruiker_id = b.id
                       and w.aangemaakt_op > now() - interval '3 hours')
   group by b.id;
  get diagnostics n = row_count;
  return n;
end $$;

-- ── Overgang: oude app-versie ────────────────────────────────────────────────
-- Bij het afsluiten met de oude app de voorraad ook als aanvraag vastleggen. Mag het
-- afsluiten nooit tegenhouden.
create or replace function public.mcr_vr_uit_afsluiting_veilig(p_afsluiting uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform public.mcr_vr_uit_afsluiting(p_afsluiting, 'afsluiting');
exception when others then
  raise warning 'mcr_vr_uit_afsluiting: %', sqlerrm;
end $$;
revoke all on function public.mcr_vr_uit_afsluiting_veilig(uuid) from public, anon, authenticated;
grant execute on function public.mcr_vr_uit_afsluiting_veilig(uuid) to app_rpc, service_role;

select public._fn_vervang('public.mgr_dag_afsluiten(uuid,date,boolean,boolean,boolean,text[],text,integer,integer,integer,jsonb,text)'::regprocedure,
  E'  perform public.mcr_dag_dicht_melden(v_id);', E'  perform public.mcr_vr_uit_afsluiting_veilig(v_id);\n  perform public.mcr_dag_dicht_melden(v_id);');
select public._fn_vervang('public.mcr_voorraad_zetten(uuid,boolean,text)'::regprocedure,
  E'   where id = p_id;\nend', E'   where id = p_id;\n  perform public.mcr_vr_van_geregeld(p_id);\nend');

-- Bestaande dagafsluitingen overzetten.
select count(public.mcr_vr_uit_afsluiting(a.id, 'oud')) from public.mcr_dagafsluiting a where a.afgesloten_op is not null;
