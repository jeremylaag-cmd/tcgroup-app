-- Verkoper verplaatsen naar een andere kraam (5 december 2026)
--
-- Bram: "heel soms switchen we gedurende de dag wel eens met personeel in de stands. Hoe
-- kunnen we dit doen dat de manager nog steeds de pauzes kan beheren." Gekozen: een knop
-- "Move to my stall". De kraammanager haalt de verkoper naar zijn kraam: de uren bij de
-- oude kraam stoppen op dat moment en lopen bij de nieuwe kraam door. Daarna staat de
-- verkoper in Today van de nieuwe kraam en regelt die manager de pauzes.
--
-- Eigenaar postgres: deze functies lezen rijen van andere kramen (zie de les van de borg:
-- als app_rpc geeft RLS dan niets terug).

-- Wie is nu ingeklokt bij een andere kraam van dezelfde markt.
create or replace function public.mgr_elders(p_kraam uuid)
returns table(uren_id uuid, gebruiker_id uuid, naam text, kraam_id uuid, kraam text, kleur text, sinds timestamptz, op_pauze boolean)
language sql stable security definer set search_path = public as $$
  select ur.id, g.id, g.naam, k.id, k.naam, coalesce(k.kleur,'#6B6A66'), ur.ingeklokt_op,
         exists (select 1 from public.mcr_pauzes p where p.uren_id = ur.id and p.gestopt_op is null and p.verwijderd_op is null)
    from public.kramen doel
    join public.kramen k on k.vestiging = doel.vestiging and k.id <> doel.id
    join public.klussen kl on kl.kraam_id = k.id
                          and kl.datum = (now() at time zone coalesce((select v.tijdzone from public.vestigingen v where v.code = doel.vestiging),'Europe/London'))::date
    join public.urenregistraties ur on ur.klus_id = kl.id and ur.uitgeklokt_op is null
    join public.gebruikers g on g.id = ur.gebruiker_id and g.rol <> 'beheerder' and not coalesce(g.kraammanager,false)
   where doel.id = p_kraam and public.mgr_kraam_ok(p_kraam)
     and g.id <> public.huidige_gebruiker()
   order by g.naam
$$;

create or replace function public.mgr_verplaatsen(p_uren uuid, p_kraam uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.huidige_gebruiker();
  u record; d record;
  v_tz text; v_dag date; v_klus uuid; v_mgr text;
  v_nu timestamptz := date_trunc('minute', now()); v_moment timestamptz;
  v_min int; v_pauze int := 0; v_id uuid;
begin
  if not public.mgr_kraam_ok(p_kraam) then
    raise exception 'You can only move someone to your own stall.' using errcode='P0002';
  end if;
  select k.id, k.naam, k.vestiging into d from public.kramen k where k.id = p_kraam;
  select ur.id, ur.gebruiker_id as gid, g.naam as gnaam, ur.ingeklokt_op, ur.uitgeklokt_op as uit, ur.notitie_beh,
         kl.kraam_id as kid, k.naam as knaam, k.vestiging as kv, kl.datum as kdatum
    into u
    from public.urenregistraties ur
    join public.gebruikers g on g.id = ur.gebruiker_id
    join public.klussen kl on kl.id = ur.klus_id
    join public.kramen k on k.id = kl.kraam_id
   where ur.id = p_uren
   for update of ur;
  if not found or u.kv <> d.vestiging then
    raise exception 'That clocking does not exist.' using errcode='P0002';
  end if;
  if u.gid = v_uid then raise exception 'You cannot move yourself.' using errcode='P0002'; end if;
  if u.uit is not null then
    raise exception '% has already clocked out.', split_part(u.gnaam,' ',1) using errcode='P0002';
  end if;
  if u.kid = p_kraam then
    raise exception '% is already at this stall.', split_part(u.gnaam,' ',1) using errcode='P0002';
  end if;
  v_tz := coalesce((select v.tijdzone from public.vestigingen v where v.code = d.vestiging), 'Europe/London');
  v_dag := (now() at time zone v_tz)::date;
  if u.kdatum <> v_dag then
    raise exception 'That clocking is not from today. Check it under Close day.' using errcode='P0002';
  end if;
  select kl.id into v_klus from public.klussen kl where kl.kraam_id = p_kraam and kl.datum = v_dag;
  if v_klus is null then
    raise exception '% has no rota for today, so nobody can be moved there.', d.naam using errcode='P0002';
  end if;
  if exists (select 1 from public.mcr_dagafsluiting a where a.kraam_id = p_kraam and a.datum = v_dag and a.afgesloten_op is not null) then
    raise exception 'This day is already closed at %. Ask Bram if something needs to change.', d.naam using errcode='P0002';
  end if;
  if exists (select 1 from public.urenregistraties x where x.gebruiker_id = u.gid and x.klus_id = v_klus) then
    raise exception '% already has hours at % today. Ask Bram to put this right.', split_part(u.gnaam,' ',1), d.naam using errcode='P0002';
  end if;

  -- Te laat ingeklokt telt dubbel: de starttijd kan dan nog in de toekomst liggen.
  -- Dan gaat de wissel in op die starttijd, zodat de regel niet vervalt.
  v_moment := greatest(v_nu, date_trunc('minute', u.ingeklokt_op));
  v_min := greatest(0, (extract(epoch from (v_moment - u.ingeklokt_op))/60)::int);
  if public.mcr_pauze_actief(u.kv, u.kdatum) then
    perform public.mcr_pauze_sluit_lopend(u.id, v_nu);
    v_pauze := least(v_min, public.mcr_pauze_som(u.id));
  end if;
  select g.naam into v_mgr from public.gebruikers g where g.id = v_uid;

  update public.urenregistraties x
     set uitgeklokt_op = v_moment, pauze_minuten = v_pauze,
         totaal_minuten = greatest(0, v_min - v_pauze), status = 'wacht',
         uit_door = v_uid, uit_op = now(),
         notitie_beh = concat_ws(' · ', nullif(x.notitie_beh,''),
           'Moved to ' || d.naam || ' by ' || coalesce(v_mgr,'?') || ' at ' || to_char(v_moment at time zone v_tz,'HH24:MI'))
   where x.id = u.id;

  -- Eerst met een tijd in het verleden invoegen en daarna goedzetten: zo ziet de regel
  -- voor live inklokken (te vroeg / te laat ten opzichte van een dienst) dit niet als
  -- een nieuwe start. Het is geen nieuwe start, de persoon was al aan het werk.
  insert into public.urenregistraties (gebruiker_id, klus_id, ingeklokt_op, status, handmatig, in_door, in_op, notitie_beh)
  values (u.gid, v_klus, v_moment - interval '10 minutes', 'lopend', true, v_uid, now(),
          'Moved from ' || u.knaam || ' by ' || coalesce(v_mgr,'?') || ' at ' || to_char(v_moment at time zone v_tz,'HH24:MI'))
  returning id into v_id;
  update public.urenregistraties x set ingeklokt_op = v_moment where x.id = v_id;

  perform public.mcr_controle_na_uren(p_kraam, v_dag, u.gid);
  return v_id;
end $$;

revoke all on function public.mgr_elders(uuid), public.mgr_verplaatsen(uuid, uuid) from public, anon;
grant execute on function public.mgr_elders(uuid), public.mgr_verplaatsen(uuid, uuid) to authenticated;
