-- Voorraad: extra's achteraf toevoegen (10 december 2026)
--
-- Bram: "bij de stocklist die ik aflever lever ik vaak nog wat extra's af (een product
-- dat niet op de lijst staat) zorg dat ik deze achteraf nog kan toevoegen".
--
-- Een extra is een regel bij de aanvraag met extra = true: niet gevraagd (gevraagd leeg),
-- wel geleverd. Extra's tellen niet mee voor alles / deels / niets en blijven staan als
-- de kraammanager de aanvraag wijzigt of Bram de uitkomst terugzet. Ze staan los in
-- mcr_vr_json ('extra'), zodat schermen die de gevraagde regels tonen niet veranderen.

alter table public.mcr_voorraad_regel add column if not exists extra boolean not null default false;

-- De gevraagde regels zonder extra's; de extra's apart.
select public._fn_vervang('public.mcr_vr_json(uuid)'::regprocedure,
  $o$from public.mcr_voorraad_regel r where r.aanvraag_id = v.id), '[]'::jsonb))$o$,
  $n$from public.mcr_voorraad_regel r where r.aanvraag_id = v.id and not r.extra), '[]'::jsonb),
    'extra', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'naam', r.naam, 'geleverd', r.geleverd) order by r.volgorde, r.naam)
                          from public.mcr_voorraad_regel r where r.aanvraag_id = v.id and r.extra), '[]'::jsonb))$n$, false);

-- De tekst van de aanvraag (pushmelding) is alleen wat gevraagd is.
select public._fn_vervang('public.mcr_vr_tekst(uuid)'::regprocedure,
  $o$from public.mcr_voorraad_regel r where r.aanvraag_id = v.id),$o$,
  $n$from public.mcr_voorraad_regel r where r.aanvraag_id = v.id and not r.extra),$n$, false);

-- Alles / deels / niets / terugzetten gaat over de gevraagde regels.
select public._fn_vervang('public.mcr_vr_uitkomst(uuid,text,jsonb,text)'::regprocedure,
  $o$aanvraag_id = p_id;$o$, $n$aanvraag_id = p_id and not extra;$n$, true);
select public._fn_vervang('public.mcr_vr_van_geregeld(uuid)'::regprocedure,
  $o$where aanvraag_id = v_id;$o$, $n$where aanvraag_id = v_id and not extra;$n$, false);

-- Wijzigt de kraammanager de aanvraag, dan blijven de extra's staan. Vraagt hij een
-- product dat al als extra stond, dan wordt dat een gewone regel.
select public._fn_vervang('public.mgr_vr_versturen(uuid,date,boolean,jsonb,text)'::regprocedure,
  $o$delete from public.mcr_voorraad_regel where aanvraag_id = v_id;$o$,
  $n$delete from public.mcr_voorraad_regel where aanvraag_id = v_id and not extra;$n$, false);
select public._fn_vervang('public.mgr_vr_versturen(uuid,date,boolean,jsonb,text)'::regprocedure,
  $o$do update set gevraagd = excluded.gevraagd;$o$,
  $n$do update set gevraagd = excluded.gevraagd, extra = false, sleutel = excluded.sleutel, volgorde = excluded.volgorde;$n$, false);

-- Export: extra's als eigen regel, onderaan de aanvraag, met "(extra)" achter het product.
select public._fn_vervang('public.mcr_vr_export(date,date)'::regprocedure,
  $o$select r.naam as product, r.gevraagd, r.geleverd, r.volgorde from public.mcr_voorraad_regel r where r.aanvraag_id = v.id$o$,
  $n$select r.naam || case when r.extra then ' (extra)' else '' end as product, r.gevraagd, r.geleverd, r.volgorde from public.mcr_voorraad_regel r where r.aanvraag_id = v.id$n$, false);

-- Een extra toevoegen, het aantal wijzigen of (aantal 0) weghalen.
create or replace function public.mcr_vr_extra(p_id uuid, p_naam text, p_aantal integer)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v public.mcr_voorraad_aanvraag; v_naam text := left(btrim(regexp_replace(coalesce(p_naam,''), '\s+', ' ', 'g')), 40);
        v_n int := coalesce(p_aantal, 0); r public.mcr_voorraad_regel;
begin
  select * into v from public.mcr_voorraad_aanvraag where id = p_id;
  if v.id is null or not public.mag_planbeheer() or not public.vest_ok(v.vestiging) or not public.in_actieve_vestiging(v.vestiging) then
    raise exception 'Je kunt deze aanvraag niet wijzigen.' using errcode='P0002';
  end if;
  if v_naam = '' then raise exception 'Vul in welk product je extra hebt geleverd.' using errcode='P0002'; end if;
  if v_n < 0 or v_n > 99 then raise exception 'Het aantal moet tussen 0 en 99 liggen.' using errcode='P0002'; end if;
  select * into r from public.mcr_voorraad_regel x where x.aanvraag_id = p_id and lower(x.naam) = lower(v_naam) limit 1;
  if r.id is not null and not r.extra then
    raise exception '% staat al op de lijst. Lever je er meer van, pas dan het aantal aan via Deels.', r.naam using errcode='P0002';
  end if;
  if v_n = 0 then
    delete from public.mcr_voorraad_regel where id = r.id;
  elsif r.id is not null then
    update public.mcr_voorraad_regel set geleverd = v_n where id = r.id;
  else
    insert into public.mcr_voorraad_regel (aanvraag_id, naam, gevraagd, geleverd, extra, volgorde)
    values (p_id, v_naam, null, v_n, true,
            900 + (select count(*) from public.mcr_voorraad_regel x where x.aanvraag_id = p_id and x.extra));
  end if;
end $$;
alter function public.mcr_vr_extra(uuid, text, integer) owner to app_rpc;
revoke all on function public.mcr_vr_extra(uuid, text, integer) from public, anon;
grant execute on function public.mcr_vr_extra(uuid, text, integer) to authenticated, service_role;

notify pgrst, 'reload schema';

-- ── Tweede versie, zelfde dag ────────────────────────────────────────────────
-- Bram: "ik wil als ik op deels druk dat ik eerst de lijst zie wat er geleverd zou moeten
-- zijn en daar onder alle producten die we hebben en dat ik dan heel simpel op het plusje
-- om min kan drukken". Eén aanroep slaat beide op: wat er van het gevraagde geleverd is
-- (zoals mcr_vr_uitkomst 'deels') en de volledige set extra's ({"naam": aantal}; wat er
-- niet in staat of op 0 staat, gaat weg). Alles geleverd wordt vanzelf 'alles', niets 'niets'.
create or replace function public.mcr_vr_deels_opslaan(p_id uuid, p_geleverd jsonb, p_extra jsonb, p_reden text default null)
returns text language plpgsql security definer set search_path to 'public' as $$
declare v_uit text; e record; v_naam text; v_n int; v_i int := 0; v_dubbel text;
begin
  if jsonb_typeof(coalesce(p_extra,'{}'::jsonb)) <> 'object' then
    raise exception 'De extra producten zijn niet goed doorgekomen.' using errcode='P0002';
  end if;
  v_uit := public.mcr_vr_uitkomst(p_id, 'deels', p_geleverd, p_reden);   -- controleert ook of je dit mag
  delete from public.mcr_voorraad_regel r
   where r.aanvraag_id = p_id and r.extra
     and not exists (select 1 from jsonb_each_text(coalesce(p_extra,'{}'::jsonb)) x
                      where lower(btrim(x.key)) = lower(r.naam) and coalesce(nullif(x.value,'')::int,0) > 0);
  for e in select * from jsonb_each_text(coalesce(p_extra,'{}'::jsonb)) loop
    v_naam := left(btrim(regexp_replace(e.key, '\s+', ' ', 'g')), 40);
    v_n := coalesce(nullif(e.value,'')::int, 0);
    if v_naam = '' or v_n <= 0 then continue; end if;
    if v_n > 99 then raise exception 'Het aantal moet tussen 0 en 99 liggen.' using errcode='P0002'; end if;
    select r.naam into v_dubbel from public.mcr_voorraad_regel r
     where r.aanvraag_id = p_id and not r.extra and lower(r.naam) = lower(v_naam) limit 1;
    if v_dubbel is not null then
      raise exception '% staat al op de lijst. Pas daar het aantal aan.', v_dubbel using errcode='P0002';
    end if;
    v_i := v_i + 1;
    update public.mcr_voorraad_regel r set geleverd = v_n, volgorde = 900 + v_i
     where r.aanvraag_id = p_id and r.extra and lower(r.naam) = lower(v_naam);
    if not found then
      insert into public.mcr_voorraad_regel (aanvraag_id, naam, gevraagd, geleverd, extra, volgorde)
      values (p_id, v_naam, null, v_n, true, 900 + v_i);
    end if;
  end loop;
  return v_uit;
end $$;
alter function public.mcr_vr_deels_opslaan(uuid, jsonb, jsonb, text) owner to app_rpc;
revoke all on function public.mcr_vr_deels_opslaan(uuid, jsonb, jsonb, text) from public, anon;
grant execute on function public.mcr_vr_deels_opslaan(uuid, jsonb, jsonb, text) to authenticated, service_role;

notify pgrst, 'reload schema';
