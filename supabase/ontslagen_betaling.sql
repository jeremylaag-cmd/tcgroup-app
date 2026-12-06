-- Ontslagen: twee manieren van betalen (6 december 2026)
--
-- Bram: "Kun je er voor zorgen dat als ik op ontslagen druk er 2 opties zijn:
-- 1, laatste betaling einde markt 2, niet meer werken maar betalen gaat door zoals normaal."
--
--  * 'slot'    (was al zo): geen facturen per ronde meer, één verzamelfactuur met alle
--              openstaande uren, betaald in de slotronde van de markt.
--  * 'normaal' (nieuw): de persoon werkt niet meer (shifts eraf, niet meer indelen,
--              aanmelden of inklokken, app alleen nog facturen en profiel), maar maakt
--              per ronde gewoon zijn factuur en wordt op de gewone betaaldatum betaald.
--
-- Wie al op ontslagen stond houdt 'slot' (lege kolom telt als 'slot').

alter table public.gebruikers
  add column if not exists ontslag_betaling text
    check (ontslag_betaling is null or ontslag_betaling in ('slot','normaal'));

-- Telt dit uur mee in de slotronde? Alleen nog bij ontslagen met betaling 'slot'.
create or replace function public.mcr_ontslag_naar_slot(p_gebruiker uuid, p_factuur uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.gebruikers g
     where g.id = p_gebruiker and g.ontslagen_op is not null
       and coalesce(g.ontslag_betaling,'slot') = 'slot'
       and (p_factuur is null
            or exists (select 1 from public.facturen f
                        where f.id = p_factuur and f.ronde_id = public.mcr_slotronde_id(g.vestiging))))
$$;

-- Factuur maken: de regels voor de verzamelfactuur gelden alleen bij betaling 'slot'.
-- Bij 'normaal' loopt het zoals bij iedereen: per ronde, vanaf de dag voor de betaaldatum 15:00.
select public._fn_vervang('public.mcr_factuur_maken(uuid)'::regprocedure,
  $o$v_g.ontslagen_op is not null$o$,
  $n$(v_g.ontslagen_op is not null and coalesce(v_g.ontslag_betaling,'slot') = 'slot')$n$, true);
select public._fn_vervang('public.mcr_factuur_maken(uuid)'::regprocedure,
  $o$  if v_g.ontslagen_op is null and greatest($o$,
  $n$  if not (v_g.ontslagen_op is not null and coalesce(v_g.ontslag_betaling,'slot') = 'slot') and greatest($n$, false);

-- Ontslaan: derde parameter p_betaling ('slot' of 'normaal'). De oude aanroep met twee
-- parameters blijft werken (standaard 'slot').
do $$
declare v text := pg_get_functiondef('public.mcr_ontslaan(uuid, text)'::regprocedure); n text;
begin
  n := replace(v, 'p_reden text DEFAULT NULL::text)',
                  'p_reden text DEFAULT NULL::text, p_betaling text DEFAULT ''slot''::text)');
  if n = v then raise exception 'mcr_ontslaan: kop niet gevonden'; end if;
  v := n;
  n := replace(v, '  if p_id = v_uid then',
    '  if p_betaling is null or p_betaling not in (''slot'',''normaal'') then' || E'\n'
    || '    raise exception ''Kies hoe er betaald wordt: in de slotronde of zoals normaal.'' using errcode=''P0002'';' || E'\n'
    || '  end if;' || E'\n' || '  if p_id = v_uid then');
  if n = v then raise exception 'mcr_ontslaan: begin niet gevonden'; end if;
  v := n;
  n := replace(v, 'ontslag_reden = nullif(btrim(coalesce(p_reden,'''')),'''')',
                  'ontslag_reden = nullif(btrim(coalesce(p_reden,'''')),''''), ontslag_betaling = p_betaling');
  if n = v then raise exception 'mcr_ontslaan: update niet gevonden'; end if;
  execute n;
end $$;
drop function public.mcr_ontslaan(uuid, text);
revoke all on function public.mcr_ontslaan(uuid, text, text) from public, anon;
grant execute on function public.mcr_ontslaan(uuid, text, text) to authenticated, app_rpc;

-- Terugdraaien: ook de betaalkeuze weg.
select public._fn_vervang('public.mcr_ontslag_terug(uuid)'::regprocedure,
  $o$set ontslagen_op = null, ontslagen_door = null, ontslag_reden = null where$o$,
  $n$set ontslagen_op = null, ontslagen_door = null, ontslag_reden = null, ontslag_betaling = null where$n$, false);

-- De betaalkeuze achteraf wijzigen bij iemand die al op ontslagen staat.
create or replace function public.mcr_ontslag_betaling_zetten(p_id uuid, p_betaling text)
returns void language plpgsql security definer set search_path = public as $$
declare g record;
begin
  if not public.is_beheerder() then
    raise exception 'Alleen een beheerder kan dit wijzigen.' using errcode='P0002';
  end if;
  if p_betaling is null or p_betaling not in ('slot','normaal') then
    raise exception 'Kies hoe er betaald wordt: in de slotronde of zoals normaal.' using errcode='P0002';
  end if;
  select * into g from public.gebruikers x where x.id = p_id for update;
  if not found or not (g.vestiging = any(public.zichtbare_vestigingen())) then
    raise exception 'Dat account bestaat niet.' using errcode='P0002';
  end if;
  if g.ontslagen_op is null then raise exception '% staat niet op ontslagen.', g.naam using errcode='P0002'; end if;
  if coalesce(g.ontslag_betaling,'slot') = p_betaling then return; end if;
  -- Is de verzamelfactuur al gemaakt, dan staan de uren daarop: niet meer omzetten.
  if p_betaling = 'normaal' and exists (
       select 1 from public.facturen f
        where f.gebruiker_id = p_id and f.ronde_id = public.mcr_slotronde_id(g.vestiging)
          and f.aangemaakt_op >= g.ontslagen_op) then
    raise exception '% heeft de verzamelfactuur al gemaakt. De betaling blijft in de slotronde.', g.naam using errcode='P0002';
  end if;
  update public.gebruikers set ontslag_betaling = p_betaling where id = p_id;
end $$;
revoke all on function public.mcr_ontslag_betaling_zetten(uuid, text) from public, anon;
grant execute on function public.mcr_ontslag_betaling_zetten(uuid, text) to authenticated, app_rpc;

-- Lezen voor Bram: met de betaalkeuze erbij.
drop function public.mcr_ontslagen();
create function public.mcr_ontslagen()
returns table(id uuid, naam text, ontslagen_op timestamptz, door text, reden text, slot_nummer integer, slot_betaaldatum date, betaling text)
language sql stable security definer set search_path = public as $$
  select * from (
    select g.id, g.naam, g.ontslagen_op, d.naam, g.ontslag_reden, s.nummer, s.betaaldatum,
           coalesce(g.ontslag_betaling,'slot')
      from public.gebruikers g
      left join public.gebruikers d on d.id = g.ontslagen_door
      left join lateral (select b.nummer, b.betaaldatum from public.betaalrondes b
                          where b.vestiging = g.vestiging order by b.nummer desc limit 1) s on true
     where g.ontslagen_op is not null
       and public.vest_ok(g.vestiging) and public.in_actieve_vestiging(g.vestiging)
     order by g.naam
  ) _r where public.mag_planbeheer()
$$;
revoke all on function public.mcr_ontslagen() from public, anon;
grant execute on function public.mcr_ontslagen() to authenticated, app_rpc;

-- Lezen voor de persoon zelf: met de betaalkeuze erbij.
drop function public.mcr_mijn_ontslag_info();
create function public.mcr_mijn_ontslag_info()
returns table(ontslagen boolean, slot_ronde_id uuid, slot_nummer integer, slot_betaaldatum date,
              klaar_op timestamp, klaar boolean, uren numeric, bedrag numeric, uren_wachtend numeric, factuur_id uuid,
              betaling text)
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
         (select f.id from public.facturen f where f.gebruiker_id = g.id and f.ronde_id = s.id),
         case when g.ontslagen_op is not null then coalesce(g.ontslag_betaling,'slot') end
    from public.gebruikers g
    left join lateral (select b.id, b.nummer, b.betaaldatum from public.betaalrondes b
                        where b.vestiging = g.vestiging order by b.nummer desc limit 1) s on true
   where g.id = public.huidige_gebruiker()
$$;
revoke all on function public.mcr_mijn_ontslag_info() from public, anon;
grant execute on function public.mcr_mijn_ontslag_info() to authenticated, app_rpc;

notify pgrst, 'reload schema';
