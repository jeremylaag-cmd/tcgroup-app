-- Kantoorbord (28 november 2026)
-- Het bord op kantoor is een losse pagina (web/bord.html) zonder gebruikersaccount.
-- Het bord wordt één keer gekoppeld met een koppelcode en krijgt dan een eigen
-- sleutel. Alles wat het bord mag zien loopt via de bord_-functies hieronder;
-- de tabellen zelf zijn voor niemand leesbaar.
--   * planning en weekbriefing: met de bordsleutel
--   * financieel: bordsleutel + pincode (sessie van 5 minuten, 5 foute pogingen
--     = 15 minuten geblokkeerd)
-- Alles is alleen Nederland (vestiging 'NL').

create table if not exists public.bord_apparaten (
  id uuid primary key default gen_random_uuid(),
  naam text not null,
  sleutel_hash text unique,
  koppelcode_hash text,
  koppelcode_tot timestamptz,
  gekoppeld_op timestamptz,
  laatst_gezien timestamptz,
  pin_fout integer not null default 0,
  pin_geblokkeerd_tot timestamptz,
  ingetrokken boolean not null default false,
  aangemaakt_op timestamptz not null default now()
);
create table if not exists public.bord_geheim (
  id integer primary key default 1 check (id = 1),
  pin_hash text not null,
  gezet_op timestamptz not null default now()
);
create table if not exists public.bord_sessies (
  token_hash text primary key,
  apparaat_id uuid not null references public.bord_apparaten(id) on delete cascade,
  geldig_tot timestamptz not null
);
alter table public.bord_apparaten enable row level security;
alter table public.bord_geheim enable row level security;
alter table public.bord_sessies enable row level security;
-- Bewust géén rechten voor anon/authenticated: alleen de functies komen erbij.
revoke all on public.bord_apparaten, public.bord_geheim, public.bord_sessies from anon, authenticated;
grant all on public.bord_apparaten, public.bord_geheim, public.bord_sessies to service_role;

-- ── Hulpjes (niet van buiten aan te roepen) ────────────────────────────────
create or replace function public.bord_vandaag() returns date
language sql stable set search_path to 'public' as $$
  select (now() at time zone 'Europe/Amsterdam')::date
$$;

create or replace function public.bord_hash(p text) returns text
language sql immutable set search_path to 'public', 'extensions' as $$
  select encode(extensions.digest(coalesce(p,''), 'sha256'), 'hex')
$$;

create or replace function public.bord_plaats(p_gemeente text, p_adres text) returns text
language sql immutable set search_path to 'public' as $$
  select coalesce(
    nullif(btrim(p_gemeente), ''),
    nullif(initcap(btrim(regexp_replace(
      (regexp_split_to_array(coalesce(p_adres,''), ','))[array_length(regexp_split_to_array(coalesce(p_adres,''), ','), 1)],
      '^\s*\d{4}\s?[A-Za-z]{2}\s*', ''))), ''),
    '')
$$;

create or replace function public.bord_check(p_sleutel text) returns uuid
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v uuid;
begin
  if coalesce(length(p_sleutel),0) < 32 then
    raise exception 'bord_onbekend' using errcode = '28000';
  end if;
  select a.id into v from public.bord_apparaten a
   where a.sleutel_hash = public.bord_hash(p_sleutel) and not a.ingetrokken;
  if v is null then
    raise exception 'bord_onbekend' using errcode = '28000';
  end if;
  update public.bord_apparaten set laatst_gezien = now()
   where id = v and (laatst_gezien is null or laatst_gezien < now() - interval '5 minutes');
  return v;
end $$;

create or replace function public.bord_sessie_ok(p_apparaat uuid, p_token text) returns boolean
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select exists (select 1 from public.bord_sessies s
                  where s.token_hash = public.bord_hash(p_token)
                    and s.apparaat_id = p_apparaat and s.geldig_tot > now())
$$;

-- Koppelcode maken: alleen vanuit de SQL-editor / door de beheerder van de database.
create or replace function public.bord_koppelcode_intern(p_naam text, p_dagen integer default 30) returns text
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v_code text := ''; b bytea := extensions.gen_random_bytes(12); i int;
begin
  for i in 0..11 loop v_code := v_code || (get_byte(b, i) % 10)::text; end loop;
  insert into public.bord_apparaten (naam, koppelcode_hash, koppelcode_tot)
  values (coalesce(nullif(btrim(p_naam),''),'Bord'), public.bord_hash(v_code), now() + make_interval(days => greatest(1, p_dagen)));
  return substr(v_code,1,4) || ' ' || substr(v_code,5,4) || ' ' || substr(v_code,9,4);
end $$;

-- ── Koppelen ───────────────────────────────────────────────────────────────
create or replace function public.bord_koppel(p_code text, p_pin text default null) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v_code text := regexp_replace(coalesce(p_code,''), '\D', '', 'g');
        v_id uuid; v_naam text; v_sleutel text; v_pin boolean; v_nieuw boolean := false;
begin
  select a.id, a.naam into v_id, v_naam from public.bord_apparaten a
   where length(v_code) = 12 and a.koppelcode_hash = public.bord_hash(v_code)
     and a.koppelcode_tot > now() and not a.ingetrokken;
  if v_id is null then
    perform pg_sleep(1);
    return jsonb_build_object('ok', false, 'fout', 'code');
  end if;
  select exists (select 1 from public.bord_geheim) into v_pin;
  if coalesce(p_pin,'') = '' then
    if not v_pin then return jsonb_build_object('ok', false, 'fout', 'pin_nodig'); end if;
  else
    if p_pin !~ '^\d{4,8}$' then return jsonb_build_object('ok', false, 'fout', 'pin_vorm'); end if;
    insert into public.bord_geheim (id, pin_hash) values (1, extensions.crypt(p_pin, extensions.gen_salt('bf')))
    on conflict (id) do update set pin_hash = excluded.pin_hash, gezet_op = now();
    -- 'where true' is nodig: via de API weigert safeupdate een DELETE zonder WHERE.
    delete from public.bord_sessies where true;
    v_nieuw := true;
  end if;
  v_sleutel := encode(extensions.gen_random_bytes(32), 'hex');
  update public.bord_apparaten
     set sleutel_hash = public.bord_hash(v_sleutel), koppelcode_hash = null, koppelcode_tot = null,
         gekoppeld_op = now(), laatst_gezien = now(), pin_fout = 0, pin_geblokkeerd_tot = null
   where id = v_id;
  return jsonb_build_object('ok', true, 'sleutel', v_sleutel, 'naam', v_naam, 'pin_gezet', v_nieuw);
end $$;

-- ── Pincode ────────────────────────────────────────────────────────────────
create or replace function public.bord_ontgrendel(p_sleutel text, p_pin text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        a public.bord_apparaten; v_hash text; v_token text; v_fout int;
begin
  select * into a from public.bord_apparaten where id = v_id for update;
  if a.pin_geblokkeerd_tot is not null and a.pin_geblokkeerd_tot > now() then
    return jsonb_build_object('ok', false, 'fout', 'geblokkeerd',
      'seconden', ceil(extract(epoch from a.pin_geblokkeerd_tot - now()))::int);
  end if;
  select pin_hash into v_hash from public.bord_geheim where id = 1;
  if v_hash is null then return jsonb_build_object('ok', false, 'fout', 'geen_pin'); end if;
  if coalesce(p_pin,'') !~ '^\d{4,8}$' or extensions.crypt(p_pin, v_hash) <> v_hash then
    v_fout := a.pin_fout + 1;
    if v_fout >= 5 then
      update public.bord_apparaten set pin_fout = 0, pin_geblokkeerd_tot = now() + interval '15 minutes' where id = v_id;
      return jsonb_build_object('ok', false, 'fout', 'geblokkeerd', 'seconden', 900);
    end if;
    update public.bord_apparaten set pin_fout = v_fout where id = v_id;
    return jsonb_build_object('ok', false, 'fout', 'pin', 'over', 5 - v_fout);
  end if;
  update public.bord_apparaten set pin_fout = 0, pin_geblokkeerd_tot = null where id = v_id;
  delete from public.bord_sessies where geldig_tot < now() or apparaat_id = v_id;
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into public.bord_sessies (token_hash, apparaat_id, geldig_tot)
  values (public.bord_hash(v_token), v_id, now() + interval '5 minutes');
  return jsonb_build_object('ok', true, 'token', v_token, 'seconden', 300);
end $$;

create or replace function public.bord_vergrendel(p_sleutel text, p_token text) returns void
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare v_id uuid := public.bord_check(p_sleutel);
begin
  delete from public.bord_sessies where apparaat_id = v_id;
end $$;

-- ── Klussen van een periode (intern) ───────────────────────────────────────
-- Eén rij per klus per dag (een klus over meer dagen staat op elke dag).
create or replace function public.bord_klussen(p_van date, p_tot date)
returns table(dag date, id uuid, naam text, categorie text, plaats text, adres text,
              vertrek time, feest_van time, feest_tot time, mensen integer, open integer,
              trucks text[], namen text[], buiten boolean)
language sql stable security definer set search_path to 'public' as $$
  select d::date, k.id, k.naam, coalesce(k.categorie,'klus'),
         public.bord_plaats(k.gemeente, k.adres), k.adres,
         coalesce(k.vertrek_tijd, k.start_tijd, k.start_opbouw),
         k.start_feest, k.einde_feest,
         ((select count(*) from public.klus_gebruikers kg where kg.klus_id = k.id)
        + (select count(*) from public.klus_losse_personen l where l.klus_id = k.id))::int,
         coalesce(public.klus_open_plekken(k.id), 0),
         coalesce((select array_agg(t.label order by t.volgorde, t.label)
                     from public.klus_trucks kt join public.trucks t on t.id = kt.truck_id
                    where kt.klus_id = k.id), '{}'),
         coalesce((select array_agg(x.n order by x.n) from (
                     select split_part(btrim(g.naam), ' ', 1) as n
                       from public.klus_gebruikers kg join public.gebruikers g on g.id = kg.gebruiker_id
                      where kg.klus_id = k.id
                     union all
                     select split_part(btrim(l.naam), ' ', 1) || ' (los)'
                       from public.klus_losse_personen l where l.klus_id = k.id) x), '{}'),
         coalesce(k.buiten, false)
    from public.klussen k
    cross join lateral generate_series(greatest(k.datum, p_van),
                                       least(coalesce(k.datum_eind, k.datum), p_tot), interval '1 day') d
   where k.vestiging = 'NL' and coalesce(k.is_optie, false) = false
     and k.datum <= p_tot and coalesce(k.datum_eind, k.datum) >= p_van
$$;

-- ── Planning ───────────────────────────────────────────────────────────────
create or replace function public.bord_planning(p_sleutel text, p_van date default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        v_nu date := public.bord_vandaag();
        v_van date := coalesce(p_van, v_nu);
        v_tot date := coalesce(p_van, v_nu) + 6;
        r jsonb;
begin
  with kl as (select * from public.bord_klussen(v_van, v_tot)),
  dagen as (
    select d::date as dag,
      coalesce((select jsonb_agg(jsonb_build_object(
          'id', k.id, 'naam', k.naam, 'plaats', k.plaats, 'adres', k.adres,
          'vertrek', to_char(k.vertrek, 'HH24:MI'), 'van', to_char(k.feest_van, 'HH24:MI'),
          'tot', to_char(k.feest_tot, 'HH24:MI'), 'mensen', k.mensen, 'open', k.open,
          'trucks', to_jsonb(k.trucks), 'namen', to_jsonb(k.namen), 'buiten', k.buiten,
          'weer', (select jsonb_build_object('max', w.temp_max, 'regen', w.neerslag_mm, 'wind', w.wind_ms)
                     from public.klus_weer w where w.klus_id = k.id and w.datum = k.dag))
          order by k.vertrek nulls last, k.naam)
        from kl k where k.dag = d::date and k.categorie = 'klus'), '[]'::jsonb) as klussen,
      coalesce((select jsonb_agg(jsonb_build_object('soort', x.categorie, 'aantal', x.n, 'mensen', x.m, 'open', x.o)
                                 order by x.categorie)
        from (select k.categorie, count(*)::int n, sum(k.mensen)::int m, sum(k.open)::int o
                from kl k where k.dag = d::date and k.categorie <> 'klus' group by k.categorie) x), '[]'::jsonb) as overig,
      (select count(distinct kt.truck_id)::int from kl k join public.klus_trucks kt on kt.klus_id = k.id
        where k.dag = d::date) as trucks
    from generate_series(v_van, v_tot, interval '1 day') d
  )
  select jsonb_build_object(
    'vandaag', v_nu, 'van', v_van, 'tot', v_tot,
    'dagen', (select jsonb_agg(jsonb_build_object('dag', dag, 'klussen', klussen, 'overig', overig, 'trucks', trucks) order by dag) from dagen),
    'trucks_totaal', (select count(*)::int from public.trucks t where coalesce(t.vestiging,'NL') = 'NL'),
    'open', coalesce((select jsonb_agg(jsonb_build_object('naam', o.naam, 'plaats', o.plaats, 'dag', o.dag,
                         'vertrek', to_char(o.vertrek, 'HH24:MI'), 'open', o.open, 'soort', o.categorie) order by o.dag, o.vertrek nulls last)
                from (select * from public.bord_klussen(v_nu, v_nu + 14) x where x.open > 0
                       order by x.dag, x.vertrek nulls last limit 12) o), '[]'::jsonb),
    'afwezig', coalesce((select jsonb_agg(distinct split_part(btrim(g.naam), ' ', 1))
                from public.beschikbaarheid b join public.gebruikers g on g.id = b.gebruiker_id
               where b.soort = 'onbeschikbaar' and b.status = 'goedgekeurd'
                 and coalesce(b.verlofsoort,'geen') <> 'geen' and coalesce(g.vestiging,'NL') = 'NL'
                 and g.gearchiveerd_op is null
                 and b.datum_start <= v_tot and coalesce(b.datum_eind, b.datum_start) >= v_van), '[]'::jsonb),
    'apk', coalesce((select jsonb_agg(jsonb_build_object('naam', t.label, 'kenteken', t.kenteken,
                         'dagen', (t.apk_vervaldatum - v_nu)) order by t.apk_vervaldatum)
                from public.trucks t where coalesce(t.vestiging,'NL') = 'NL'
                 and t.apk_vervaldatum is not null and t.apk_vervaldatum <= v_nu + 30), '[]'::jsonb),
    'dubbel', coalesce((select jsonb_agg(jsonb_build_object('naam', x.label, 'dag', x.dag) order by x.dag)
                from (select t.label, k.dag from public.bord_klussen(v_nu, v_nu + 14) k
                        join public.klus_trucks kt on kt.klus_id = k.id
                        join public.trucks t on t.id = kt.truck_id
                       group by t.label, k.dag having count(distinct k.id) > 1) x), '[]'::jsonb),
    'uren_wacht', (select count(*)::int from public.urenregistraties u
                     join public.gebruikers g on g.id = u.gebruiker_id
                    where u.status = 'wacht' and coalesce(g.vestiging,'NL') = 'NL')
  ) into r;
  return r;
end $$;

-- ── Weekbriefing ───────────────────────────────────────────────────────────
create or replace function public.bord_briefing(p_sleutel text, p_van date default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        v_nu date := public.bord_vandaag();
        v_ma date := coalesce(p_van, v_nu - (extract(isodow from v_nu)::int - 1));
        v_zo date;
        v_bel int := greatest(0, public.instelling_getal('bel_weken', 3)::int);
        r jsonb;
begin
  v_ma := v_ma - (extract(isodow from v_ma)::int - 1);
  v_zo := v_ma + 6;
  with kl as (select * from public.bord_klussen(v_ma, v_zo) where categorie = 'klus'),
  vorig as (select * from public.bord_klussen(v_ma - 7, v_ma - 1) where categorie = 'klus'),
  perdag as (select dag, count(*)::int n, (select count(distinct kt.truck_id)::int from kl k2
                 join public.klus_trucks kt on kt.klus_id = k2.id where k2.dag = kl.dag) t
               from kl group by dag),
  bellen as (
    select distinct k.klant from public.klussen k
     where k.vestiging = 'NL' and coalesce(nullif(btrim(k.klant),''),'') <> ''
       and coalesce(k.is_optie,false) = false and k.datum < v_nu
       and (((k.aangemaakt_op at time zone 'Europe/Amsterdam')::date + interval '1 year') - make_interval(weeks => v_bel))::date <= v_nu
       and ((k.aangemaakt_op at time zone 'Europe/Amsterdam')::date + interval '1 year')::date >= v_nu - 30
       and not exists (select 1 from public.klussen n where lower(btrim(n.klant)) = lower(btrim(k.klant))
                        and n.datum >= v_nu and coalesce(n.is_optie,false) = false)
  )
  select jsonb_build_object(
    'vandaag', v_nu, 'van', v_ma, 'tot', v_zo, 'week', extract(week from v_ma)::int,
    'klussen', (select count(*)::int from kl),
    'klussen_vorig', (select count(*)::int from vorig),
    'drukste', (select jsonb_build_object('dag', dag, 'klussen', n, 'trucks', t) from perdag order by n desc, dag limit 1),
    'open_totaal', (select coalesce(sum(open),0)::int from (select distinct on (id) id, open from kl) x),
    'afwezig', coalesce((select jsonb_agg(distinct split_part(btrim(g.naam), ' ', 1))
                from public.beschikbaarheid b join public.gebruikers g on g.id = b.gebruiker_id
               where b.soort = 'onbeschikbaar' and b.status = 'goedgekeurd'
                 and coalesce(b.verlofsoort,'geen') <> 'geen' and coalesce(g.vestiging,'NL') = 'NL'
                 and g.gearchiveerd_op is null
                 and b.datum_start <= v_zo and coalesce(b.datum_eind, b.datum_start) >= v_ma), '[]'::jsonb),
    'komt', coalesce((select jsonb_agg(jsonb_build_object('naam', x.naam, 'plaats', x.plaats, 'dag', x.dag,
                        'vertrek', to_char(x.vertrek,'HH24:MI'), 'mensen', x.mensen, 'open', x.open,
                        'trucks', to_jsonb(x.trucks)) order by x.dag, x.vertrek nulls last)
               from (select * from kl order by (mensen + open) desc, dag limit 5) x), '[]'::jsonb),
    'open', coalesce((select jsonb_agg(jsonb_build_object('naam', x.naam, 'dag', x.dag, 'open', x.open) order by x.dag)
               from (select distinct on (id) * from kl where open > 0) x), '[]'::jsonb),
    'zonder_truck', coalesce((select jsonb_agg(jsonb_build_object('naam', x.naam, 'dag', x.dag) order by x.dag)
               from (select distinct on (id) * from kl where cardinality(trucks) = 0) x), '[]'::jsonb),
    'zonder_adres', coalesce((select jsonb_agg(jsonb_build_object('naam', x.naam, 'dag', x.dag) order by x.dag)
               from (select distinct on (id) * from kl where coalesce(btrim(adres),'') = '') x), '[]'::jsonb),
    'apk', coalesce((select jsonb_agg(jsonb_build_object('naam', t.label, 'kenteken', t.kenteken,
                         'dagen', (t.apk_vervaldatum - v_nu)) order by t.apk_vervaldatum)
                from public.trucks t where coalesce(t.vestiging,'NL') = 'NL'
                 and t.apk_vervaldatum is not null and t.apk_vervaldatum <= v_nu + 30), '[]'::jsonb),
    'bellen', coalesce((select jsonb_agg(klant order by klant) from bellen), '[]'::jsonb),
    'uren_wacht', (select count(*)::int from public.urenregistraties u
                     join public.gebruikers g on g.id = u.gebruiker_id
                    where u.status = 'wacht' and coalesce(g.vestiging,'NL') = 'NL'),
    'vorig_zonder_omzet', coalesce((select jsonb_agg(x.naam order by x.dag)
               from (select distinct on (v.id) v.naam, v.dag, v.id from vorig v
                      where v.dag < v_nu and not exists (select 1 from public.klus_financieel f
                              where f.klus_id = v.id and coalesce(f.omzet,0) + coalesce(f.tb_omzet,0) > 0)) x), '[]'::jsonb),
    'nieuw_vastgelegd', (select count(*)::int from public.klussen k
                          where k.vestiging = 'NL' and coalesce(k.categorie,'klus') = 'klus'
                            and coalesce(k.is_optie,false) = false
                            and (k.aangemaakt_op at time zone 'Europe/Amsterdam')::date between v_ma - 7 and v_ma - 1)
  ) into r;
  return r;
end $$;

-- ── Financieel (alleen met een geldige pincodesessie) ──────────────────────
create or replace function public.bord_financieel(p_sleutel text, p_token text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        v_nu date := public.bord_vandaag();
        v_jaar int := extract(year from public.bord_vandaag())::int;
        v_lasten numeric := coalesce((select waarde::numeric from public.instellingen where sleutel = 'werkgeverslasten_pct'), 0) / 100;
        v_sec int; r jsonb;
begin
  if not public.bord_sessie_ok(v_id, p_token) then
    return jsonb_build_object('ok', false, 'fout', 'sessie');
  end if;
  select ceil(extract(epoch from s.geldig_tot - now()))::int into v_sec
    from public.bord_sessies s where s.token_hash = public.bord_hash(p_token);

  with loon as (
    select u.klus_id, sum(coalesce(u.totaal_minuten,0)/60.0 * coalesce(g.uurloon,0)) * (1 + v_lasten) as bedrag
      from public.urenregistraties u join public.gebruikers g on g.id = u.gebruiker_id
     where u.status = 'goedgekeurd' and u.klus_id is not null group by u.klus_id
  ),
  kl as (
    select k.id, k.naam, k.datum, coalesce(k.categorie,'klus') as categorie,
           extract(month from k.datum)::int as mnd, (k.datum <= v_nu) as gedraaid,
           coalesce(f.omzet,0) + coalesce(f.tb_omzet,0) as omzet,
           coalesce(f.kosten,0) + coalesce(f.afdracht,0)
             + case when k.categorie = 'franklins' then public.franklins_bestelkosten(k.datum) else 0 end as kosten,
           coalesce(l.bedrag,0) as loon
      from public.klussen k
      left join public.klus_financieel f on f.klus_id = k.id
      left join loon l on l.klus_id = k.id
     where k.vestiging = 'NL' and extract(year from k.datum)::int = v_jaar and coalesce(k.is_optie,false) = false
  ),
  mnd as (
    select m.maand,
           coalesce((select t.bedrag from public.maand_targets t where t.jaar = v_jaar and t.maand = m.maand), 0) as target,
           coalesce(sum(kl.omzet)  filter (where kl.gedraaid), 0) as omzet,
           coalesce(sum(kl.omzet)  filter (where not kl.gedraaid), 0) as agenda,
           coalesce(sum(kl.kosten) filter (where kl.gedraaid), 0) as kosten,
           coalesce(sum(kl.loon)   filter (where kl.gedraaid), 0) as loon
      from generate_series(1,12) as m(maand) left join kl on kl.mnd = m.maand
     group by m.maand
  )
  select jsonb_build_object(
    'ok', true, 'seconden', v_sec, 'vandaag', v_nu, 'jaar', v_jaar,
    'maand', extract(month from v_nu)::int,
    'maanden', (select jsonb_agg(jsonb_build_object('maand', maand, 'target', round(target), 'omzet', round(omzet),
                   'agenda', round(agenda), 'kosten', round(kosten), 'loon', round(loon)) order by maand) from mnd),
    'klussen', coalesce((select jsonb_agg(jsonb_build_object('naam', x.naam, 'datum', x.datum, 'omzet', round(x.omzet),
                   'kosten', round(x.kosten + x.loon), 'marge', round(x.omzet - x.kosten - x.loon)) order by x.datum desc)
                 from (select * from kl where gedraaid and categorie = 'klus' and omzet > 0
                        order by datum desc limit 6) x), '[]'::jsonb),
    'zonder_omzet', (select count(*)::int from kl where gedraaid and categorie = 'klus' and omzet = 0
                       and datum >= v_nu - 30 and datum < v_nu),
    'uren_wacht', (select count(*)::int from public.urenregistraties u
                     join public.gebruikers g on g.id = u.gebruiker_id
                    where u.status = 'wacht' and coalesce(g.vestiging,'NL') = 'NL'),
    'afgesloten', (select jsonb_build_object('jaar', a.jaar, 'maand', a.maand)
                     from public.maand_afsluiting a order by a.jaar desc, a.maand desc limit 1)
  ) into r;
  return r;
end $$;

-- ── Wie mag wat aanroepen ──────────────────────────────────────────────────
revoke all on function public.bord_check(text), public.bord_sessie_ok(uuid, text),
  public.bord_koppelcode_intern(text, integer), public.bord_klussen(date, date),
  public.bord_hash(text) from public, anon, authenticated;
grant execute on function public.bord_koppel(text, text), public.bord_ontgrendel(text, text),
  public.bord_vergrendel(text, text), public.bord_planning(text, date),
  public.bord_briefing(text, date), public.bord_financieel(text, text),
  public.bord_vandaag(), public.bord_plaats(text, text) to anon, authenticated;
