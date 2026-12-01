-- Kleding inleveren en borg terugbetalen (1 december 2026). Migratie `borg_terug`.
--
-- Hoe het werkt
--   * De kraammanager vinkt per kledingstuk af dat het terug is: in orde of beschadigd
--     (met toelichting). Dat komt in mcr_kleding_inname. De aantallen op de persoon
--     (kleding_polo, kleding_schort) blijven staan: die zeggen wat er is uitgegeven.
--   * In orde = de borg van dat stuk gaat terug. Beschadigd = Bram beslist per geval
--     (besluit 'terug' of 'houden').
--   * De borg gaat terug als losse betaling, niet via een factuur. Bram vinkt af dat hij
--     heeft overgemaakt (mcr_borg_terug).
--   * Inleveren kan tot en met de laatste marktdag; daarna kan alleen Bram het nog zetten.
--
-- De bestaande borgberekening (factuur_inhouding, mcr_ronde_uitbetaling) kijkt nu naar wat
-- nog uit staat in plaats van naar wat er is uitgegeven, zodat een ingeleverd stuk niet
-- ook nog eens via een factuur terugkomt en er voor een ingeleverd stuk geen borg meer
-- wordt ingehouden. Een inname telt alleen voor rondes waarvan de periode op of na de
-- dag van inleveren eindigt: eerdere rondes blijven zoals ze waren.
-- Zonder innames is de uitkomst precies dezelfde als voorheen.

create table if not exists public.mcr_kleding_inname (
  id            uuid primary key default gen_random_uuid(),
  gebruiker_id  uuid not null references public.gebruikers(id) on delete cascade,
  soort         text not null check (soort in ('polo','schort')),
  staat         text not null check (staat in ('goed','beschadigd')),
  opmerking     text,
  door          uuid references public.gebruikers(id) on delete set null,
  op            timestamptz not null default now(),
  datum         date not null,
  besluit       text check (besluit in ('terug','houden')),
  besluit_door  uuid references public.gebruikers(id) on delete set null,
  besluit_op    timestamptz,
  unique (gebruiker_id, soort)
);
create table if not exists public.mcr_borg_terug (
  id            uuid primary key default gen_random_uuid(),
  gebruiker_id  uuid not null references public.gebruikers(id) on delete cascade,
  bedrag        numeric not null check (bedrag > 0),
  betaald_op    timestamptz not null default now(),
  door          uuid references public.gebruikers(id) on delete set null
);
create index if not exists mcr_borg_terug_gebruiker on public.mcr_borg_terug (gebruiker_id);

revoke all on public.mcr_kleding_inname, public.mcr_borg_terug from public, anon, authenticated;
grant select, insert, update, delete on public.mcr_kleding_inname, public.mcr_borg_terug to app_rpc, service_role;
alter table public.mcr_kleding_inname enable row level security;
alter table public.mcr_borg_terug enable row level security;
drop policy if exists "rpc mcr_kleding_inname" on public.mcr_kleding_inname;
create policy "rpc mcr_kleding_inname" on public.mcr_kleding_inname for all to app_rpc using (true) with check (true);
drop policy if exists "rpc mcr_borg_terug" on public.mcr_borg_terug;
create policy "rpc mcr_borg_terug" on public.mcr_borg_terug for all to app_rpc using (true) with check (true);

-- ── Hulpfuncties ─────────────────────────────────────────────────────────────

-- Laatste marktdag van een vestiging: de laatste dag met een kraamshift.
create or replace function public.mcr_markt_einde(p_vest text)
returns date language sql stable security definer set search_path to 'public' as $$
  select max(kl.datum) from public.klussen kl where kl.vestiging = p_vest and kl.kraam_id is not null
$$;

-- Borg van wat iemand nog heeft (niet ingeleverd op of voor p_tot; null = vandaag).
create or replace function public.mcr_borg_nu(p_gebruiker uuid, p_tot date)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select public.mcr_kleding_borg(g.vestiging,
           case when exists (select 1 from public.mcr_kleding_inname i where i.gebruiker_id = g.id and i.soort = 'polo'
                              and (p_tot is null or i.datum <= p_tot)) then 0 else g.kleding_polo end,
           case when exists (select 1 from public.mcr_kleding_inname i where i.gebruiker_id = g.id and i.soort = 'schort'
                              and (p_tot is null or i.datum <= p_tot)) then 0 else g.kleding_schort end)
    from public.gebruikers g where g.id = p_gebruiker
$$;

-- Borg van wat iemand heeft ingeleverd (op of voor p_tot; null = vandaag), ongeacht de staat.
create or replace function public.mcr_borg_ingeleverd(p_gebruiker uuid, p_tot date)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select coalesce(public.mcr_kleding_borg(g.vestiging,
           case when exists (select 1 from public.mcr_kleding_inname i where i.gebruiker_id = g.id and i.soort = 'polo'
                              and (p_tot is null or i.datum <= p_tot)) then g.kleding_polo else 0 end,
           case when exists (select 1 from public.mcr_kleding_inname i where i.gebruiker_id = g.id and i.soort = 'schort'
                              and (p_tot is null or i.datum <= p_tot)) then g.kleding_schort else 0 end), 0)
    from public.gebruikers g where g.id = p_gebruiker
$$;

-- Wat er bij iemand in totaal is ingehouden: vastgezette rondes, en van de andere rondes
-- wat op de factuur staat.
create or replace function public.mcr_borg_ingehouden(p_gebruiker uuid)
returns numeric language sql stable security definer set search_path to 'public' as $$
  select coalesce((select sum(v.borg_in - v.borg_terug) from public.mcr_ronde_verrekening v
                    where v.gebruiker_id = p_gebruiker and v.ingetrokken_op is null), 0)
       + coalesce((select sum(coalesce(f.borg_in,0) - coalesce(f.borg_terug,0)) from public.facturen f
                    where f.gebruiker_id = p_gebruiker
                      and not exists (select 1 from public.mcr_ronde_verrekening v2
                                       where v2.ronde_id = f.ronde_id and v2.gebruiker_id = f.gebruiker_id
                                         and v2.ingetrokken_op is null)), 0)
$$;

-- De stand van iemands borg: ingehouden, wat teruggaat, wat gehouden wordt, wat op een
-- beslissing wacht, wat al is terugbetaald en wat nog open staat.
create or replace function public.mcr_borg_stand(p_gebruiker uuid)
returns table(ingehouden numeric, terug numeric, houden numeric, wacht numeric, betaald numeric, open numeric)
language sql stable security definer set search_path to 'public' as $$
  with g as (select * from public.gebruikers where id = p_gebruiker),
  st as (
    select coalesce(sum(case when i.staat = 'goed' or i.besluit = 'terug' then x.borg end), 0) a_terug,
           coalesce(sum(case when i.besluit = 'houden' then x.borg end), 0) a_houd,
           coalesce(sum(case when i.staat = 'beschadigd' and i.besluit is null then x.borg end), 0) a_wacht
      from g join public.mcr_kleding_inname i on i.gebruiker_id = g.id
      cross join lateral (select public.mcr_kleding_borg(g.vestiging,
                                   case when i.soort = 'polo' then g.kleding_polo else 0 end,
                                   case when i.soort = 'schort' then g.kleding_schort else 0 end) borg) x
  ), w as (select public.mcr_borg_ingehouden(p_gebruiker) w),
  b as (select coalesce(sum(t.bedrag), 0) betaald from public.mcr_borg_terug t where t.gebruiker_id = p_gebruiker)
  select w.w,
         least(st.a_terug, greatest(0, w.w - st.a_houd - st.a_wacht)),
         least(st.a_houd, w.w),
         least(st.a_wacht, greatest(0, w.w - st.a_houd)),
         b.betaald,
         greatest(0, least(st.a_terug, greatest(0, w.w - st.a_houd - st.a_wacht)) - b.betaald)
    from st, w, b
$$;

-- Eén kledingstuk op ingeleverd zetten (of terugdraaien met p_staat = null). Controleert
-- geen rechten: alleen aan te roepen vanuit mgr_inname_zetten en mcr_inname_zetten.
create or replace function public.mcr_inname_schrijven(p_id uuid, p_soort text, p_staat text, p_opmerking text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare g record; v_opm text := nullif(btrim(coalesce(p_opmerking,'')), ''); v_tz text; v_oud record;
begin
  if p_soort not in ('polo','schort') then raise exception 'Unknown item.' using errcode='P0002'; end if;
  if p_staat is not null and p_staat not in ('goed','beschadigd') then raise exception 'Unknown state.' using errcode='P0002'; end if;
  select * into g from public.gebruikers x where x.id = p_id;
  if not found then raise exception 'That person does not exist.' using errcode='P0002'; end if;
  select * into v_oud from public.mcr_kleding_inname i where i.gebruiker_id = p_id and i.soort = p_soort;
  if exists (select 1 from public.mcr_borg_terug t where t.gebruiker_id = p_id)
     and (p_staat is null or (v_oud.id is not null and v_oud.staat is distinct from p_staat)) then
    raise exception 'The deposit has already been paid back. Ask Bram to change this.' using errcode='P0002';
  end if;
  if p_staat is null then
    delete from public.mcr_kleding_inname i where i.gebruiker_id = p_id and i.soort = p_soort;
    return;
  end if;
  if coalesce(case when p_soort = 'polo' then g.kleding_polo else g.kleding_schort end, 0) = 0 then
    raise exception 'This person does not have that item.' using errcode='P0002';
  end if;
  if p_staat = 'beschadigd' and coalesce(length(v_opm), 0) < 3 then
    raise exception 'Say what is wrong with it, so Bram can decide about the deposit.' using errcode='P0002';
  end if;
  select coalesce(v.tijdzone, 'Europe/London') into v_tz from public.vestigingen v where v.code = g.vestiging;
  insert into public.mcr_kleding_inname as i (gebruiker_id, soort, staat, opmerking, door, datum)
  values (p_id, p_soort, p_staat, case when p_staat = 'beschadigd' then left(v_opm, 300) end,
          public.huidige_gebruiker(), (now() at time zone coalesce(v_tz, 'Europe/London'))::date)
  on conflict (gebruiker_id, soort) do update
     set staat = excluded.staat, opmerking = excluded.opmerking, door = excluded.door, op = now(),
         besluit      = case when i.staat = excluded.staat then i.besluit end,
         besluit_door = case when i.staat = excluded.staat then i.besluit_door end,
         besluit_op   = case when i.staat = excluded.staat then i.besluit_op end;
end $$;

-- ── Kraammanager ─────────────────────────────────────────────────────────────

create or replace function public.mgr_inname_lijst()
returns table(id uuid, naam text, maat text, polo integer, schort integer, laatste date,
              polo_staat text, polo_opmerking text, polo_door text, polo_op timestamptz,
              schort_staat text, schort_opmerking text, schort_door text, schort_op timestamptz,
              sluit date, dicht boolean, betaald boolean)
language sql stable security definer set search_path to 'public' as $$ select * from (
  select g.id, g.naam, g.shirtmaat, coalesce(g.kleding_polo,0), coalesce(g.kleding_schort,0),
         (select max(kl.datum) from public.klus_gebruikers kg join public.klussen kl on kl.id = kg.klus_id
           where kg.gebruiker_id = g.id and kl.kraam_id is not null),
         ip.staat, ip.opmerking, dp.naam, ip.op,
         isc.staat, isc.opmerking, ds.naam, isc.op,
         public.mcr_markt_einde(g.vestiging),
         (now() at time zone coalesce(v.tijdzone,'Europe/London'))::date > public.mcr_markt_einde(g.vestiging),
         exists (select 1 from public.mcr_borg_terug t where t.gebruiker_id = g.id)
    from public.gebruikers g
    left join public.vestigingen v on v.code = g.vestiging
    left join public.mcr_kleding_inname ip on ip.gebruiker_id = g.id and ip.soort = 'polo'
    left join public.gebruikers dp on dp.id = ip.door
    left join public.mcr_kleding_inname isc on isc.gebruiker_id = g.id and isc.soort = 'schort'
    left join public.gebruikers ds on ds.id = isc.door
   where g.rol <> 'beheerder' and coalesce(g.goedgekeurd,false) and g.gearchiveerd_op is null
     and not coalesce(g.kraammanager,false)
     and g.id <> public.huidige_gebruiker()
     and coalesce(g.kleding_polo,0) + coalesce(g.kleding_schort,0) > 0
     and public.vest_ok(g.vestiging) and public.in_actieve_vestiging(g.vestiging)
   order by g.naam
 ) _r where public.is_kraammanager() $$;

create or replace function public.mgr_inname_zetten(p_id uuid, p_soort text, p_staat text, p_opmerking text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_vest text; v_einde date; v_tz text;
begin
  if not public.is_kraammanager() then
    raise exception 'Only a stall manager can take in uniform.' using errcode='P0002';
  end if;
  select x.vestiging into v_vest from public.gebruikers x
   where x.id = p_id and x.rol <> 'beheerder' and x.id <> public.huidige_gebruiker()
     and not coalesce(x.kraammanager,false)
     and coalesce(x.goedgekeurd,false) and x.gearchiveerd_op is null
     and public.vest_ok(x.vestiging) and public.in_actieve_vestiging(x.vestiging);
  if v_vest is null then raise exception 'That person does not exist.' using errcode='P0002'; end if;
  v_einde := public.mcr_markt_einde(v_vest);
  select coalesce(v.tijdzone,'Europe/London') into v_tz from public.vestigingen v where v.code = v_vest;
  if v_einde is not null and (now() at time zone coalesce(v_tz,'Europe/London'))::date > v_einde then
    raise exception 'Uniform return closed on %, the last market day. Ask Bram.', to_char(v_einde, 'FMDD FMMonth') using errcode='P0002';
  end if;
  perform public.mcr_inname_schrijven(p_id, p_soort, p_staat, p_opmerking);
end $$;

-- ── Beheer (Bram) ────────────────────────────────────────────────────────────

create or replace function public.mcr_borg_overzicht()
returns table(id uuid, naam text, manager boolean, maat text, polo integer, schort integer,
              borg_polo numeric, borg_schort numeric, laatste date,
              polo_staat text, polo_opmerking text, polo_door text, polo_op timestamptz, polo_besluit text,
              schort_staat text, schort_opmerking text, schort_door text, schort_op timestamptz, schort_besluit text,
              ingehouden numeric, terug numeric, houden numeric, wacht numeric, betaald numeric, open numeric,
              betaald_op timestamptz, sort_code text, bank_account text, iban text, sluit date, dicht boolean)
language sql stable security definer set search_path to 'public' as $$ select * from (
  select g.id, g.naam, coalesce(g.kraammanager,false), g.shirtmaat, coalesce(g.kleding_polo,0), coalesce(g.kleding_schort,0),
         public.mcr_kleding_borg(g.vestiging, 1, 0), public.mcr_kleding_borg(g.vestiging, 0, 1),
         (select max(kl.datum) from public.klus_gebruikers kg join public.klussen kl on kl.id = kg.klus_id
           where kg.gebruiker_id = g.id and kl.kraam_id is not null),
         ip.staat, ip.opmerking, dp.naam, ip.op, ip.besluit,
         isc.staat, isc.opmerking, ds.naam, isc.op, isc.besluit,
         s.ingehouden, s.terug, s.houden, s.wacht, s.betaald, s.open,
         (select max(t.betaald_op) from public.mcr_borg_terug t where t.gebruiker_id = g.id),
         g.sort_code, g.bank_account, g.iban,
         public.mcr_markt_einde(g.vestiging),
         (now() at time zone coalesce(v.tijdzone,'Europe/London'))::date > public.mcr_markt_einde(g.vestiging)
    from public.gebruikers g
    left join public.vestigingen v on v.code = g.vestiging
    left join public.mcr_kleding_inname ip on ip.gebruiker_id = g.id and ip.soort = 'polo'
    left join public.gebruikers dp on dp.id = ip.door
    left join public.mcr_kleding_inname isc on isc.gebruiker_id = g.id and isc.soort = 'schort'
    left join public.gebruikers ds on ds.id = isc.door
    cross join lateral public.mcr_borg_stand(g.id) s
   where g.rol <> 'beheerder'
     and public.vest_ok(g.vestiging) and public.in_actieve_vestiging(g.vestiging)
     and (coalesce(g.kleding_polo,0) + coalesce(g.kleding_schort,0) > 0 or s.ingehouden > 0 or s.betaald > 0)
   order by g.naam
 ) _r where public.mag_kraambeheer() $$;

create or replace function public.mcr_inname_zetten(p_id uuid, p_soort text, p_staat text, p_opmerking text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.mag_kraambeheer() then
    raise exception 'Alleen een beheerder van deze vestiging kan dit.' using errcode='P0002';
  end if;
  if not exists (select 1 from public.gebruikers x
                  where x.id = p_id and x.vestiging in (select unnest(public.zichtbare_vestigingen()))) then
    raise exception 'Die persoon bestaat niet.' using errcode='P0002';
  end if;
  perform public.mcr_inname_schrijven(p_id, p_soort, p_staat, p_opmerking);
end $$;

-- Beschadigd: Bram beslist of de borg van dat stuk teruggaat ('terug') of blijft ('houden').
create or replace function public.mcr_inname_besluit(p_id uuid, p_soort text, p_besluit text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare i record;
begin
  if not public.mag_kraambeheer() then
    raise exception 'Alleen een beheerder van deze vestiging kan dit.' using errcode='P0002';
  end if;
  if p_besluit is not null and p_besluit not in ('terug','houden') then
    raise exception 'Kies teruggeven of houden.' using errcode='P0002';
  end if;
  select x.* into i from public.mcr_kleding_inname x join public.gebruikers g on g.id = x.gebruiker_id
   where x.gebruiker_id = p_id and x.soort = p_soort
     and g.vestiging in (select unnest(public.zichtbare_vestigingen()));
  if i.id is null or i.staat <> 'beschadigd' then
    raise exception 'Dit stuk staat niet als beschadigd ingeleverd.' using errcode='P0002';
  end if;
  if i.besluit is distinct from p_besluit
     and exists (select 1 from public.mcr_borg_terug t where t.gebruiker_id = p_id) then
    raise exception 'De borg is al terugbetaald. Haal eerst het vinkje betaald weg.' using errcode='P0002';
  end if;
  update public.mcr_kleding_inname
     set besluit = p_besluit,
         besluit_door = case when p_besluit is null then null else public.huidige_gebruiker() end,
         besluit_op   = case when p_besluit is null then null else now() end
   where id = i.id;
end $$;

-- Afvinken dat de borg is overgemaakt (p_aan) of dat vinkje weer weghalen.
create or replace function public.mcr_borg_terug_betaald(p_id uuid, p_aan boolean)
returns numeric language plpgsql security definer set search_path to 'public' as $$
declare v_open numeric;
begin
  if not public.mag_kraambeheer() then
    raise exception 'Alleen een beheerder van deze vestiging kan dit.' using errcode='P0002';
  end if;
  if not exists (select 1 from public.gebruikers x
                  where x.id = p_id and x.vestiging in (select unnest(public.zichtbare_vestigingen()))) then
    raise exception 'Die persoon bestaat niet.' using errcode='P0002';
  end if;
  if coalesce(p_aan, false) then
    select s.open into v_open from public.mcr_borg_stand(p_id) s;
    if coalesce(v_open, 0) <= 0 then
      raise exception 'Er staat voor deze persoon geen borg klaar om terug te betalen.' using errcode='P0002';
    end if;
    insert into public.mcr_borg_terug (gebruiker_id, bedrag, door) values (p_id, v_open, public.huidige_gebruiker());
    return v_open;
  end if;
  delete from public.mcr_borg_terug t
   where t.id = (select t2.id from public.mcr_borg_terug t2 where t2.gebruiker_id = p_id order by t2.betaald_op desc limit 1);
  return 0;
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'public.mcr_markt_einde(text)', 'public.mcr_borg_nu(uuid,date)', 'public.mcr_borg_ingeleverd(uuid,date)',
    'public.mcr_borg_ingehouden(uuid)', 'public.mcr_borg_stand(uuid)', 'public.mcr_inname_schrijven(uuid,text,text,text)',
    'public.mgr_inname_lijst()', 'public.mgr_inname_zetten(uuid,text,text,text)', 'public.mcr_borg_overzicht()',
    'public.mcr_inname_zetten(uuid,text,text,text)', 'public.mcr_inname_besluit(uuid,text,text)',
    'public.mcr_borg_terug_betaald(uuid,boolean)'] loop
    execute format('alter function %s owner to app_rpc', f);
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to app_rpc, service_role', f);
  end loop;
  foreach f in array array[
    'public.mgr_inname_lijst()', 'public.mgr_inname_zetten(uuid,text,text,text)', 'public.mcr_borg_overzicht()',
    'public.mcr_inname_zetten(uuid,text,text,text)', 'public.mcr_inname_besluit(uuid,text,text)',
    'public.mcr_borg_terug_betaald(uuid,boolean)'] loop
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- De rekenfuncties lezen gebruikers en innames op id en mogen niet afhangen van wie er is
-- ingelogd (factuur_inhouding is ook van postgres). Als eigenaar app_rpc gaven ze niets
-- terug zodra de rij voor die rol niet zichtbaar was, en werd er geen borg meer ingehouden.
-- (Los toegepast als migratie `borg_terug_hulpfuncties_eigenaar`.)
alter function public.mcr_borg_nu(uuid,date) owner to postgres;
alter function public.mcr_borg_ingeleverd(uuid,date) owner to postgres;
alter function public.mcr_borg_ingehouden(uuid) owner to postgres;
alter function public.mcr_borg_stand(uuid) owner to postgres;
alter function public.mcr_markt_einde(text) owner to postgres;

-- ── Bestaande borgberekening: kijk naar wat nog uit staat ────────────────────

select public._fn_vervang('public.mcr_ronde_uitbetaling(uuid)'::regprocedure,
  'and vast.borg > public.mcr_kleding_borg(g.vestiging, g.kleding_polo, g.kleding_schort)',
  'and greatest(0, vast.borg - public.mcr_borg_ingeleverd(g.id, b.periode_tot)) > public.mcr_borg_nu(g.id, b.periode_tot)');
select public._fn_vervang('public.mcr_ronde_uitbetaling(uuid)'::regprocedure,
  'public.mcr_kleding_borg(g.vestiging, g.kleding_polo, g.kleding_schort) borg_nu,',
  'public.mcr_borg_nu(g.id, b.periode_tot) borg_nu,');
select public._fn_vervang('public.mcr_ronde_uitbetaling(uuid)'::regprocedure,
  'coalesce(vast.borg,0) borg_al,',
  'greatest(0, coalesce(vast.borg,0) - public.mcr_borg_ingeleverd(g.id, b.periode_tot)) borg_al,');

select public._fn_vervang('public.factuur_inhouding(uuid)'::regprocedure,
  'v_borg_nu := public.mcr_kleding_borg(g.vestiging, g.kleding_polo, g.kleding_schort);',
  'v_borg_nu := public.mcr_borg_nu(g.id, b.periode_tot);');
select public._fn_vervang('public.factuur_inhouding(uuid)'::regprocedure,
  E'    v_boetes_open := greatest(0, coalesce((select sum(vv.boete)',
  E'    v_borg_al := greatest(0, v_borg_al - public.mcr_borg_ingeleverd(g.id, b.periode_tot));\n    v_boetes_open := greatest(0, coalesce((select sum(vv.boete)');
