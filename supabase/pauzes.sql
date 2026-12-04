-- Pauzes: de kraammanager start en stopt elke pauze (4 december 2026).
--
-- Besluiten van Bram: de echte minuten tellen (geen minimum meer), alleen de
-- manager start/stopt, ook korte loopjes, +15 min voor wie weggaat zonder het
-- te vragen, herinnering aan de manager na 20 minuten, geen melding aan de
-- verkoper, pauzes van managers zelf worden niet geregistreerd.
--
-- Opzet: mcr_pauzes is de lijst met losse pauzes. urenregistraties.pauze_minuten
-- blijft het getal waar uren, factuur en loonkosten mee rekenen; de
-- pauzefuncties zetten het steeds op de som van de lijst. De bestaande
-- schermen om pauze of tijd met de hand te zetten blijven werken.
--
-- Het gaat per markt in op de datum in vestiging_instellingen
-- 'pauze_manager_vanaf'. Voor die datum blijft alles zoals het was.
-- Geen drop/delete: opnieuw draaien kan.

create table if not exists public.mcr_pauzes (
  id            uuid primary key default gen_random_uuid(),
  uren_id       uuid not null references public.urenregistraties(id) on delete cascade,
  gebruiker_id  uuid not null,
  kraam_id      uuid,
  soort         text not null check (soort in ('gemeten','toegevoegd')),
  gestart_op    timestamptz not null default now(),
  gestopt_op    timestamptz,
  minuten       integer check (minuten is null or minuten between 0 and 600),
  gestart_door  uuid,
  gestopt_door  uuid,
  aangepast_door uuid,
  aangepast_op  timestamptz,
  reden         text,
  verwijderd_op timestamptz,
  verwijderd_door uuid,
  herinnerd_op  timestamptz,
  aangemaakt_op timestamptz not null default now()
);
create index if not exists mcr_pauzes_uren on public.mcr_pauzes (uren_id);
create unique index if not exists mcr_pauzes_een_lopend on public.mcr_pauzes (uren_id)
  where gestopt_op is null and verwijderd_op is null;

revoke all on public.mcr_pauzes from public, anon, authenticated;
grant select, insert, update, delete on public.mcr_pauzes to app_rpc, service_role;
alter table public.mcr_pauzes enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname='public' and tablename='mcr_pauzes' and policyname='rpc mcr_pauzes') then
    create policy "rpc mcr_pauzes" on public.mcr_pauzes for all to app_rpc using (true) with check (true);
  end if;
  if not exists (select 1 from pg_trigger where tgname='zz_audit' and tgrelid='public.mcr_pauzes'::regclass) then
    create trigger zz_audit after insert or update on public.mcr_pauzes for each row execute function public.audit_schrijf();
  end if;
end $$;

-- ── Hulpfuncties ─────────────────────────────────────────────────────────
create or replace function public.mcr_pauze_actief(p_vestiging text, p_datum date)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select coalesce((select p_datum >= nullif(trim(i.waarde),'')::date
                     from public.vestiging_instellingen i
                    where i.vestiging = p_vestiging and i.sleutel = 'pauze_manager_vanaf'), false)
$$;

create or replace function public.mcr_pauze_som(p_uren uuid)
returns integer language sql stable security definer set search_path to 'public' as $$
  select coalesce(sum(p.minuten),0)::int from public.mcr_pauzes p
   where p.uren_id = p_uren and p.verwijderd_op is null and p.gestopt_op is not null
$$;

-- Hele minuten tussen twee tijdstippen, zoals ze op het scherm staan (HH:MM).
create or replace function public.mcr_pauze_min(p_van timestamptz, p_tot timestamptz)
returns integer language sql immutable as $$
  select greatest(0, (extract(epoch from (date_trunc('minute', p_tot) - date_trunc('minute', p_van)))/60)::int)
$$;

create or replace function public.mcr_pauze_sluit_lopend(p_uren uuid, p_op timestamptz)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update public.mcr_pauzes p
     set gestopt_op = greatest(p.gestart_op, coalesce(p_op, now())),
         minuten = public.mcr_pauze_min(p.gestart_op, greatest(p.gestart_op, coalesce(p_op, now()))),
         gestopt_door = public.huidige_gebruiker()
   where p.uren_id = p_uren and p.gestopt_op is null and p.verwijderd_op is null;
end $$;

-- pauze_minuten (en het totaal, als er al is uitgeklokt) gelijk aan de lijst.
create or replace function public.mcr_pauze_bijwerken(p_uren uuid)
returns integer language plpgsql security definer set search_path to 'public' as $$
declare v_som int := public.mcr_pauze_som(p_uren);
begin
  update public.urenregistraties u
     set pauze_minuten = v_som,
         totaal_minuten = case when u.uitgeklokt_op is null then u.totaal_minuten
                               else greatest(0, (extract(epoch from (u.uitgeklokt_op - u.ingeklokt_op))/60)::int - v_som) end,
         pauze_door = public.huidige_gebruiker(), pauze_op = now()
   where u.id = p_uren and u.status in ('lopend','wacht') and u.factuur_id is null
     and (coalesce(u.pauze_minuten,0) <> v_som);
  return v_som;
end $$;

-- Mag deze manager iets met de pauzes van deze registratie? Geeft de gegevens
-- terug of een foutmelding in het Engels.
create or replace function public.mgr_pauze_uren(p_uren uuid)
returns table(gebruiker_id uuid, naam text, kraam_id uuid, kraam text, vestiging text, datum date, uitgeklokt_op timestamptz, pauze integer)
language plpgsql stable security definer set search_path to 'public' as $$
declare u record; v_mijn uuid;
begin
  if not public.is_kraammanager() then
    raise exception 'Only a stall manager can do this.' using errcode='P0002';
  end if;
  select g.manager_kraam_id into v_mijn from public.gebruikers g where g.id = public.huidige_gebruiker();
  select ur.id, ur.gebruiker_id as gid, g.naam as gnaam, ur.status, ur.factuur_id, ur.uitgeklokt_op as uit,
         coalesce(ur.pauze_minuten,0) as pz, kl.kraam_id as kid, k.naam as knaam, k.vestiging as kv, kl.datum as kdatum
    into u
    from public.urenregistraties ur
    join public.gebruikers g on g.id = ur.gebruiker_id
    join public.klussen kl on kl.id = ur.klus_id
    join public.kramen k on k.id = kl.kraam_id
   where ur.id = p_uren and public.vest_ok(g.vestiging) and public.in_actieve_vestiging(g.vestiging);
  if not found then raise exception 'That clocking does not exist.' using errcode='P0002'; end if;
  if v_mijn is not null and u.kid <> v_mijn then
    raise exception 'This person works at another stall; only that stall''s manager can do this.' using errcode='P0002';
  end if;
  if u.gid = public.huidige_gebruiker() then
    raise exception 'You cannot register your own breaks.' using errcode='P0002';
  end if;
  if u.status not in ('lopend','wacht') or u.factuur_id is not null then
    raise exception 'These hours have already been approved; only Bram can change them now.' using errcode='P0002';
  end if;
  if exists (select 1 from public.mcr_dagafsluiting a where a.kraam_id = u.kid and a.datum = u.kdatum and a.afgesloten_op is not null) then
    raise exception 'This day is already closed. Ask Bram to change it.' using errcode='P0002';
  end if;
  if not public.mcr_pauze_actief(u.kv, u.kdatum) then
    raise exception 'Breaks in the app have not started yet for this day.' using errcode='P0002';
  end if;
  gebruiker_id := u.gid; naam := u.gnaam; kraam_id := u.kid; kraam := u.knaam; vestiging := u.kv;
  datum := u.kdatum; uitgeklokt_op := u.uit; pauze := u.pz;
  return next;
end $$;

create or replace function public.mcr_pauze_log(p_uren uuid, p_gebruiker uuid, p_van int, p_naar int, p_reden text)
returns void language sql security definer set search_path to 'public' as $$
  insert into public.mcr_wijzigingen (door, gebruiker_id, uren_id, soort, van, naar, reden)
  values (public.huidige_gebruiker(), p_gebruiker, p_uren, 'pauze', p_van::text, p_naar::text, left(p_reden, 300))
$$;

-- ── Kraammanager: start, stop, +15, ongedaan maken, aanpassen ────────────
create or replace function public.mgr_pauze_start(p_uren uuid)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare u record; v_id uuid;
begin
  select * into u from public.mgr_pauze_uren(p_uren);
  if u.uitgeklokt_op is not null then
    raise exception '% has already clocked out.', split_part(u.naam,' ',1) using errcode='P0002';
  end if;
  if exists (select 1 from public.mcr_pauzes p where p.uren_id = p_uren and p.gestopt_op is null and p.verwijderd_op is null) then
    raise exception '% is already on break.', split_part(u.naam,' ',1) using errcode='P0002';
  end if;
  insert into public.mcr_pauzes (uren_id, gebruiker_id, kraam_id, soort, gestart_op, gestart_door)
  values (p_uren, u.gebruiker_id, u.kraam_id, 'gemeten', now(), public.huidige_gebruiker())
  returning id into v_id;
  return v_id;
end $$;

-- Zonder p_minuten: de pauze stopt nu. Met p_minuten: "they were back
-- earlier", de pauze duurde zo lang (nooit langer dan tot nu).
create or replace function public.mgr_pauze_stop(p_uren uuid, p_minuten integer default null, p_reden text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare u record; p record; v_nu timestamptz := now(); v_echt int; v_min int; v_stop timestamptz; v_van int; v_naar int;
begin
  select * into u from public.mgr_pauze_uren(p_uren);
  select * into p from public.mcr_pauzes x where x.uren_id = p_uren and x.gestopt_op is null and x.verwijderd_op is null for update;
  if not found then raise exception '% is not on break.', split_part(u.naam,' ',1) using errcode='P0002'; end if;
  v_echt := public.mcr_pauze_min(p.gestart_op, v_nu);
  if p_minuten is null then
    v_min := v_echt; v_stop := v_nu;
  else
    if p_minuten < 0 or p_minuten > v_echt then
      raise exception 'Pick a time between 0 and % minutes.', v_echt using errcode='P0002';
    end if;
    v_min := p_minuten; v_stop := date_trunc('minute', p.gestart_op) + make_interval(mins => p_minuten);
  end if;
  v_van := u.pauze;
  update public.mcr_pauzes
     set gestopt_op = v_stop, minuten = v_min, gestopt_door = public.huidige_gebruiker(),
         aangepast_door = case when p_minuten is null then aangepast_door else public.huidige_gebruiker() end,
         aangepast_op   = case when p_minuten is null then aangepast_op else v_nu end,
         reden = case when p_minuten is null then reden else coalesce(nullif(public.schoon_kort(p_reden),''), 'Forgot to tap Back') end
   where id = p.id;
  v_naar := public.mcr_pauze_bijwerken(p_uren);
  if p_minuten is not null and p_minuten <> v_echt then
    perform public.mcr_pauze_log(p_uren, u.gebruiker_id, v_van + v_echt, v_naar,
      'Break from ' || to_char(p.gestart_op at time zone public.mkt_tz(u.vestiging),'HH24:MI') || ': ' || v_echt || ' → ' || v_min || ' min. '
      || coalesce(nullif(public.schoon_kort(p_reden),''), 'Forgot to tap Back'));
  end if;
  return jsonb_build_object('id', p.id, 'minuten', v_min, 'totaal', v_naar);
end $$;

create or replace function public.mgr_pauze_plus15(p_uren uuid)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare u record; v_id uuid; v_naar int;
begin
  select * into u from public.mgr_pauze_uren(p_uren);
  if u.uitgeklokt_op is not null then
    raise exception '% has already clocked out.', split_part(u.naam,' ',1) using errcode='P0002';
  end if;
  insert into public.mcr_pauzes (uren_id, gebruiker_id, kraam_id, soort, gestart_op, gestopt_op, minuten, gestart_door, gestopt_door)
  values (p_uren, u.gebruiker_id, u.kraam_id, 'toegevoegd', now(), now(), 15, public.huidige_gebruiker(), public.huidige_gebruiker())
  returning id into v_id;
  v_naar := public.mcr_pauze_bijwerken(p_uren);
  perform public.mcr_pauze_log(p_uren, u.gebruiker_id, u.pauze, v_naar, '+15 min added (left without asking)');
  return v_id;
end $$;

-- Undo binnen twee minuten, alleen door wie het deed.
--   'start' / 'plus': de pauze verdwijnt;  'stop': de pauze loopt weer door.
create or replace function public.mgr_pauze_ongedaan(p_id uuid, p_wat text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare p record; u record; v_ik uuid := public.huidige_gebruiker();
begin
  select * into p from public.mcr_pauzes x where x.id = p_id for update;
  if not found or p.verwijderd_op is not null then raise exception 'That break does not exist any more.' using errcode='P0002'; end if;
  select * into u from public.mgr_pauze_uren(p.uren_id);
  if p_wat in ('start','plus') then
    if p.gestart_door is distinct from v_ik or p.aangemaakt_op < now() - interval '2 minutes' then
      raise exception 'Too late to undo. Use Edit and give a reason.' using errcode='P0002';
    end if;
    update public.mcr_pauzes set verwijderd_op = now(), verwijderd_door = v_ik, reden = coalesce(reden, 'Undo') where id = p_id;
    if p.soort = 'toegevoegd' then
      -- De regel in het logboek van deze +15 hoort er dan ook niet meer.
      update public.mcr_wijzigingen w set reden = '+15 min added, undone straight away', naar = w.van
       where w.id = (select w2.id from public.mcr_wijzigingen w2
                      where w2.uren_id = p.uren_id and w2.door = v_ik and w2.soort = 'pauze'
                        and w2.reden like '+15 min added (left%' and w2.op > now() - interval '3 minutes'
                      order by w2.op desc limit 1);
    end if;
  elsif p_wat = 'stop' then
    if p.soort <> 'gemeten' or p.gestopt_op is null or p.gestopt_door is distinct from v_ik
       or coalesce(p.aangepast_op, p.gestopt_op) < now() - interval '2 minutes' and p.gestopt_op < now() - interval '2 minutes' then
      raise exception 'Too late to undo. Use Edit and give a reason.' using errcode='P0002';
    end if;
    if u.uitgeklokt_op is not null then raise exception '% has already clocked out.', split_part(u.naam,' ',1) using errcode='P0002'; end if;
    update public.mcr_pauzes set gestopt_op = null, minuten = null, gestopt_door = null where id = p_id;
  else
    raise exception 'Unknown undo.' using errcode='P0002';
  end if;
  perform public.mcr_pauze_bijwerken(p.uren_id);
end $$;

-- Een afgelopen pauze aanpassen (0 = weghalen). Reden verplicht.
create or replace function public.mgr_pauze_aanpassen(p_id uuid, p_minuten integer, p_reden text)
returns integer language plpgsql security definer set search_path to 'public' as $$
declare p record; u record; v_reden text := nullif(public.schoon_kort(p_reden),''); v_naar int;
begin
  select * into p from public.mcr_pauzes x where x.id = p_id for update;
  if not found or p.verwijderd_op is not null then raise exception 'That break does not exist any more.' using errcode='P0002'; end if;
  select * into u from public.mgr_pauze_uren(p.uren_id);
  if p.gestopt_op is null then raise exception 'This break is still running. Tap Back first.' using errcode='P0002'; end if;
  if p_minuten is null or p_minuten < 0 or p_minuten > 240 then
    raise exception 'Fill in the minutes (0 to 240).' using errcode='P0002';
  end if;
  if v_reden is null then raise exception 'Give a short reason.' using errcode='P0002'; end if;
  if p_minuten = p.minuten then return u.pauze; end if;
  if p_minuten = 0 then
    update public.mcr_pauzes set verwijderd_op = now(), verwijderd_door = public.huidige_gebruiker(), reden = v_reden where id = p_id;
  else
    update public.mcr_pauzes
       set minuten = p_minuten,
           gestopt_op = case when soort = 'gemeten' then date_trunc('minute', gestart_op) + make_interval(mins => p_minuten) else gestopt_op end,
           aangepast_door = public.huidige_gebruiker(), aangepast_op = now(), reden = v_reden
     where id = p_id;
  end if;
  v_naar := public.mcr_pauze_bijwerken(p.uren_id);
  perform public.mcr_pauze_log(p.uren_id, u.gebruiker_id, u.pauze, v_naar,
    case when p.soort = 'toegevoegd' then '+15 min' else 'Break from ' || to_char(p.gestart_op at time zone public.mkt_tz(u.vestiging),'HH24:MI') end
    || ': ' || p.minuten || ' → ' || p_minuten || ' min. ' || v_reden);
  return v_naar;
end $$;

-- ── Lezen ────────────────────────────────────────────────────────────────
create or replace function public.mcr_pauze_json(p_uren uuid)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'totaal', (select coalesce(u.pauze_minuten,0) from public.urenregistraties u where u.id = p_uren),
    'som', public.mcr_pauze_som(p_uren),
    'lopend', (select jsonb_build_object('id', p.id, 'sinds', p.gestart_op, 'door', split_part(coalesce(g.naam,''),' ',1))
                 from public.mcr_pauzes p left join public.gebruikers g on g.id = p.gestart_door
                where p.uren_id = p_uren and p.gestopt_op is null and p.verwijderd_op is null limit 1),
    'lijst', coalesce((select jsonb_agg(jsonb_build_object(
                 'id', p.id, 'soort', p.soort, 'van', p.gestart_op, 'tot', p.gestopt_op, 'min', p.minuten,
                 'door', split_part(coalesce(g.naam,''),' ',1), 'terug_door', split_part(coalesce(g2.naam,''),' ',1),
                 'aangepast_door', split_part(coalesce(g3.naam,''),' ',1), 'reden', p.reden) order by p.gestart_op)
               from public.mcr_pauzes p
               left join public.gebruikers g on g.id = p.gestart_door
               left join public.gebruikers g2 on g2.id = p.gestopt_door
               left join public.gebruikers g3 on g3.id = p.aangepast_door
              where p.uren_id = p_uren and p.gestopt_op is not null and p.verwijderd_op is null), '[]'::jsonb))
$$;

-- Manager: de pauzes van iedereen die vandaag bij zijn kramen geklokt heeft.
create or replace function public.mgr_pauzes_vandaag()
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare v_dag date := (now() at time zone public.mkt_tz())::date; v jsonb; v_actief boolean;
begin
  if not public.is_kraammanager() then
    raise exception 'Only a stall manager can see this.' using errcode='P0002';
  end if;
  v_actief := public.mcr_pauze_actief(public.actieve_vestiging(), v_dag);
  if v_actief then
    select coalesce(jsonb_object_agg(u.id::text, public.mcr_pauze_json(u.id)), '{}'::jsonb) into v
      from public.urenregistraties u
      join public.klussen kl on kl.id = u.klus_id and kl.datum = v_dag
     where kl.kraam_id is not null and public.mgr_kraam_ok(kl.kraam_id);
  end if;
  return jsonb_build_object('actief', coalesce(v_actief,false), 'nu', now(),
    'herinnering', coalesce((select nullif(trim(i.waarde),'')::int from public.vestiging_instellingen i
                              where i.vestiging = public.actieve_vestiging() and i.sleutel = 'pauze_herinnering_minuten'), 20),
    'uren', coalesce(v, '{}'::jsonb));
end $$;

-- Manager (eigen kramen) en beheer: de pauzes per registratie over een periode.
create or replace function public.mcr_pauzes_lijst(p_van date, p_tot date)
returns table(uren_id uuid, pauzes jsonb)
language sql stable security definer set search_path to 'public' as $$
  select u.id, public.mcr_pauze_json(u.id)
    from public.urenregistraties u
    join public.klussen kl on kl.id = u.klus_id
    join public.kramen kr on kr.id = kl.kraam_id
   where kl.datum between p_van and p_tot and p_tot - p_van <= 62
     and exists (select 1 from public.mcr_pauzes p where p.uren_id = u.id)
     and public.vest_ok(kr.vestiging) and public.in_actieve_vestiging(kr.vestiging)
     and (public.mag_planbeheer()
          or (public.is_kraammanager()
              and kr.id = coalesce((select m.manager_kraam_id from public.gebruikers m where m.id = public.huidige_gebruiker()), kr.id)))
$$;

-- Verkoper: mijn eigen pauzes van de lopende registratie.
create or replace function public.mcr_mijn_pauze()
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare v_uid uuid := public.huidige_gebruiker(); r record;
begin
  if v_uid is null then return jsonb_build_object('actief', false); end if;
  select u.id, k.vestiging as kv, kl.datum into r
    from public.urenregistraties u
    join public.klussen kl on kl.id = u.klus_id
    join public.kramen k on k.id = kl.kraam_id
   where u.gebruiker_id = v_uid and u.uitgeklokt_op is null
   order by u.ingeklokt_op desc limit 1;
  if not found or not public.mcr_pauze_actief(r.kv, r.datum) then return jsonb_build_object('actief', false); end if;
  return public.mcr_pauze_json(r.id) || jsonb_build_object('actief', true, 'nu', now());
end $$;

-- ── Herinnering aan de manager: pauze loopt langer dan 20 minuten ────────
create or replace function public.mcr_pauze_meldingen()
returns void language plpgsql security definer set search_path to 'public' as $$
declare r record; v_n int;
begin
  for r in
    select p.id, p.uren_id, p.gebruiker_id as gid, p.gestart_op, g.naam, k.id as kid, k.naam as kraam, k.vestiging as kv, kl.id as klus_id, kl.datum
      from public.mcr_pauzes p
      join public.urenregistraties u on u.id = p.uren_id and u.uitgeklokt_op is null
      join public.klussen kl on kl.id = u.klus_id
      join public.kramen k on k.id = kl.kraam_id
      join public.gebruikers g on g.id = p.gebruiker_id
     where p.gestopt_op is null and p.verwijderd_op is null and p.herinnerd_op is null
       and p.gestart_op <= now() - make_interval(mins => coalesce((select nullif(trim(i.waarde),'')::int
             from public.vestiging_instellingen i where i.vestiging = k.vestiging and i.sleutel = 'pauze_herinnering_minuten'), 20))
  loop
    insert into public.push_wachtrij (gebruiker_id, soort, klus_id, over_gebruiker, regel)
    select m.id, 'mcr_pauze_lang', r.klus_id, r.gid,
           r.naam || ' · ' || r.kraam || ' · on break since ' || to_char(r.gestart_op at time zone public.mkt_tz(r.kv),'HH24:MI')
      from (select public.mcr_afsluiters(r.kid, r.datum) as mid) a
      join public.gebruikers m on m.id = a.mid and m.push_token is not null and m.gearchiveerd_op is null
     where a.mid <> r.gid;
    update public.mcr_pauzes set herinnerd_op = now() where id = r.id;
  end loop;
  -- Is de pauze intussen gestopt, dan hoeft de melding niet meer.
  update public.push_wachtrij w set verwerkt_op = now(), uitslag = 'vervallen'
   where w.verwerkt_op is null and w.soort = 'mcr_pauze_lang'
     and not exists (select 1 from public.mcr_pauzes p join public.urenregistraties u on u.id = p.uren_id
                      where u.klus_id = w.klus_id and p.gebruiker_id = w.over_gebruiker
                        and p.gestopt_op is null and p.verwijderd_op is null);
end $$;

-- ── Uitklokken sluit een lopende pauze ───────────────────────────────────
create or replace function public.mcr_pauze_bij_uitklokken()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if old.uitgeklokt_op is null and new.uitgeklokt_op is not null then
    perform public.mcr_pauze_sluit_lopend(new.id, least(now(), new.uitgeklokt_op));
  end if;
  return new;
end $$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname='ac_mcr_pauze_uitklokken' and tgrelid='public.urenregistraties'::regclass) then
    create trigger ac_mcr_pauze_uitklokken before update of uitgeklokt_op on public.urenregistraties
      for each row execute function public.mcr_pauze_bij_uitklokken();
  end if;
end $$;

-- ── Rechten ──────────────────────────────────────────────────────────────
do $$
declare f text;
begin
  foreach f in array array[
    'public.mgr_pauze_start(uuid)', 'public.mgr_pauze_stop(uuid,integer,text)', 'public.mgr_pauze_plus15(uuid)',
    'public.mgr_pauze_ongedaan(uuid,text)', 'public.mgr_pauze_aanpassen(uuid,integer,text)',
    'public.mgr_pauzes_vandaag()', 'public.mcr_pauzes_lijst(date,date)', 'public.mcr_mijn_pauze()'] loop
    execute format('alter function %s owner to app_rpc', f);
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to app_rpc, authenticated, service_role', f);
  end loop;
  foreach f in array array[
    'public.mcr_pauze_actief(text,date)', 'public.mcr_pauze_som(uuid)', 'public.mcr_pauze_min(timestamptz,timestamptz)',
    'public.mcr_pauze_sluit_lopend(uuid,timestamptz)', 'public.mcr_pauze_bijwerken(uuid)', 'public.mgr_pauze_uren(uuid)',
    'public.mcr_pauze_log(uuid,uuid,integer,integer,text)', 'public.mcr_pauze_json(uuid)', 'public.mcr_pauze_bij_uitklokken()'] loop
    execute format('alter function %s owner to app_rpc', f);
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to app_rpc, service_role', f);
  end loop;
  -- Draait vanuit push_wachtrij_bundels (eigenaar postgres).
  revoke all on function public.mcr_pauze_meldingen() from public, anon, authenticated;
  grant execute on function public.mcr_pauze_meldingen() to service_role;
end $$;

-- ── Bestaande functies: bij uitklokken telt de som van de pauzes ─────────
-- Kleine, gecontroleerde vervangingen in de functies zoals ze nu in de
-- database staan. Elk blok stopt met een fout als het ankerpunt ontbreekt.
do $$
declare d text; n text; a text; b text;
begin
  -- 1. Verkoper klokt uit.
  d := pg_get_functiondef('public.tag_uitklokken(text,boolean,text,integer)'::regprocedure);
  if position('mcr_pauze_actief' in d) = 0 then
    a := E'  v_pauze := least(v_pauze, v_min);\n  update public.urenregistraties\n     set uitgeklokt_op = now(),';
    if position(a in d) = 0 then raise exception 'tag_uitklokken: ankerpunt niet gevonden'; end if;
    b := E'  if v_kraam_id is not null and public.mcr_pauze_actief(\n       (select k.vestiging from public.kramen k where k.id = v_kraam_id),\n       (select kl.datum from public.klussen kl where kl.id = v_reg.klus_id)) then\n    -- Pauzes via de kraammanager: een lopende pauze stopt nu, de som telt.\n    perform public.mcr_pauze_sluit_lopend(v_reg.id, now());\n    v_pauze := public.mcr_pauze_som(v_reg.id);\n  end if;\n' || a;
    execute replace(d, a, b);
  end if;

  -- 2. Vergeten uit te klokken (automatisch, te laat, opnieuw inklokken).
  d := pg_get_functiondef('public.mcr_vergeten_sluiten(uuid,text,integer)'::regprocedure);
  if position('mcr_pauze_actief' in d) = 0 then
    a := E'  v_pauze := least(v_min, case when v_min > v_drempel * 60 then v_norm else 0 end);\n';
    if position(a in d) = 0 then raise exception 'mcr_vergeten_sluiten: ankerpunt niet gevonden'; end if;
    b := a || E'  if public.mcr_pauze_actief(r.kv, (select kl.datum from public.urenregistraties u2 join public.klussen kl on kl.id = u2.klus_id where u2.id = r.id)) then\n    perform public.mcr_pauze_sluit_lopend(r.id, v_eind);\n    v_pauze := least(v_min, public.mcr_pauze_som(r.id));\n  end if;\n';
    execute replace(d, a, b);
  end if;

  -- 3. Bram: Aandacht nodig › Vastzetten.
  d := pg_get_functiondef('public.mcr_uur_vastzetten(uuid,text,boolean)'::regprocedure);
  if position('mcr_pauze_actief' in d) = 0 then
    a := E'when v_min >= v_drempel * 60 then v_pmin else 0 end;\n';
    if position(a in d) = 0 then raise exception 'mcr_uur_vastzetten: ankerpunt niet gevonden'; end if;
    b := a || E'  if public.mcr_pauze_actief(v_r.vestiging, v_r.datum) then\n    perform public.mcr_pauze_sluit_lopend(p_uren, v_uit);\n    v_pauze := least(v_min, greatest(coalesce(v_r.pauze_minuten,0), public.mcr_pauze_som(p_uren)));\n  end if;\n';
    execute replace(d, a, b);
  end if;

  -- 4. Meldingen: herinnering "still on break" naar de manager, opent Today.
  d := pg_get_functiondef('public.push_wachtrij_bundels()'::regprocedure);
  if position('mcr_pauze_lang' in d) = 0 then
    n := d;
    a := E'raise warning ''mcr_klok_meldingen: %'', sqlerrm;\n  end;\n';
    if position(a in n) = 0 then raise exception 'bundels: ankerpunt 1 niet gevonden'; end if;
    n := replace(n, a, a || E'  begin\n    perform public.mcr_pauze_meldingen();\n  exception when others then\n    raise warning ''mcr_pauze_meldingen: %'', sqlerrm;\n  end;\n');
    a := 'x.soort in (''mcr_niet_in'',''mcr_nog_in''))';
    if position(a in n) = 0 then raise exception 'bundels: ankerpunt 2 niet gevonden'; end if;
    n := replace(n, a, 'x.soort in (''mcr_niet_in'',''mcr_nog_in'',''mcr_pauze_lang''))');
    a := 'when ''mcr_niet_in'' then case when t.nl then case when t.n = 1 then split_part(t.regels, '' '', 1) || '' is nog niet ingeklokt''';
    if position(a in n) = 0 then raise exception 'bundels: ankerpunt 3 niet gevonden'; end if;
    n := replace(n, a, E'when ''mcr_pauze_lang'' then case when t.n = 1 then split_part(t.regels, '' '', 1) || '' is still on break'' else t.n || '' people are still on break'' end\n           ' || a);
    a := 'when ''mcr_niet_in'' then t.regels || E''\n'' || case when t.nl then ''Tik om te bellen of in te klokken.''';
    if position(a in n) = 0 then raise exception 'bundels: ankerpunt 4 niet gevonden'; end if;
    n := replace(n, a, E'when ''mcr_pauze_lang'' then t.regels || E''\\n'' || ''Still away? Tap Back when they have returned.''\n           ' || a);
    a := 'when t.soort = ''mcr_niet_in'' then ''mcr-today''';
    if position(a in n) = 0 then raise exception 'bundels: ankerpunt 5 niet gevonden'; end if;
    n := replace(n, a, 'when t.soort in (''mcr_niet_in'',''mcr_pauze_lang'') then ''mcr-today''');
    execute n;
  end if;
end $$;
