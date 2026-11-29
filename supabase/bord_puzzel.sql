-- Kantoorbord, deel 2: puzzelen (29 november 2026)
-- Mensen en trucks over de klussen van een dag of weekend schuiven. Alleen met een
-- geldige pincodesessie. Het bord houdt de wijzigingen zelf vast als concept en
-- stuurt ze in één keer naar bord_puzzel_definitief; gaat er één mis, dan gaat
-- er niets door.
-- Bezetting: de database blijft de baas via klus_open_plekken(); het bord rekent
-- alleen mee om het concept te kunnen tonen (zie claude/bezetting-een-regel.md).
-- Nog niet: een pushmelding naar wie is ingepland (de app doet dat via de
-- edge function stuur-notificatie, en die vraagt een ingelogde beheerder).

create or replace function public.bord_verleng(p_sleutel text, p_token text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
begin
  update public.bord_sessies set geldig_tot = now() + interval '5 minutes'
   where token_hash = public.bord_hash(p_token) and apparaat_id = v_id and geldig_tot > now();
  if not found then return jsonb_build_object('ok', false, 'fout', 'sessie'); end if;
  return jsonb_build_object('ok', true, 'seconden', 300);
end $$;

create or replace function public.bord_puzzel(p_sleutel text, p_token text, p_van date default null, p_tot date default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        v_nu date := public.bord_vandaag();
        v_van date; v_tot date; r jsonb;
begin
  if not public.bord_sessie_ok(v_id, p_token) then
    return jsonb_build_object('ok', false, 'fout', 'sessie');
  end if;
  v_van := greatest(coalesce(p_van, v_nu), v_nu);
  v_tot := least(greatest(coalesce(p_tot, v_van), v_van), v_van + 3);
  update public.bord_sessies set geldig_tot = now() + interval '5 minutes'
   where token_hash = public.bord_hash(p_token) and apparaat_id = v_id;

  select jsonb_build_object(
    'ok', true, 'vandaag', v_nu, 'van', v_van, 'tot', v_tot, 'seconden', 300,
    'klussen', coalesce((select jsonb_agg(jsonb_build_object(
        'id', k.id, 'dag', greatest(k.datum, v_van), 'eind', least(coalesce(k.datum_eind, k.datum), v_tot),
        'naam', k.naam, 'soort', coalesce(k.categorie, 'klus'),
        'plaats', public.bord_plaats(k.gemeente, k.adres),
        'vertrek', to_char(coalesce(k.vertrek_tijd, k.start_tijd, k.start_opbouw), 'HH24:MI'),
        'nodig', greatest(coalesce(k.personeel_nodig, 0), 0),
        'shifts', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'naam', s.naam,
                      'van', to_char(s.start_tijd, 'HH24:MI'), 'tot', to_char(s.eind_tijd, 'HH24:MI'),
                      'nodig', greatest(coalesce(s.personeel_nodig, 0), 0)) order by s.volgorde, s.start_tijd)
                    from public.klus_shifts s where s.klus_id = k.id), '[]'::jsonb),
        'mensen', coalesce((select jsonb_agg(jsonb_build_object('id', kg.gebruiker_id, 'shift', kg.shift_id, 'naam', g.naam) order by g.naam)
                    from public.klus_gebruikers kg left join public.gebruikers g on g.id = kg.gebruiker_id
                   where kg.klus_id = k.id), '[]'::jsonb),
        'los', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'naam', l.naam, 'shift', l.shift_id) order by l.aangemaakt_op)
                    from public.klus_losse_personen l where l.klus_id = k.id), '[]'::jsonb),
        'trucks', coalesce((select jsonb_agg(kt.truck_id) from public.klus_trucks kt where kt.klus_id = k.id), '[]'::jsonb))
        order by greatest(k.datum, v_van),
                 (case coalesce(k.categorie, 'klus') when 'klus' then 0 when 'franklins' then 1 else 2 end),
                 coalesce(k.vertrek_tijd, k.start_tijd, k.start_opbouw) nulls last, k.naam)
      from public.klussen k
     where k.vestiging = 'NL' and coalesce(k.is_optie, false) = false and k.kraam_id is null
       and k.datum <= v_tot and coalesce(k.datum_eind, k.datum) >= v_van), '[]'::jsonb),
    'mensen', coalesce((select jsonb_agg(jsonb_build_object(
        'id', g.id, 'naam', g.naam, 'rol', g.rol, 'rijbewijs', coalesce(g.rijbewijs, ''),
        'vrij', coalesce((select jsonb_agg(jsonb_build_object(
                    'van', greatest(b.datum_start, v_van), 'tot', least(coalesce(b.datum_eind, b.datum_start), v_tot),
                    'hard', (b.status = 'goedgekeurd' and b.tijd_start is null and b.tijd_eind is null)))
                  from public.beschikbaarheid b
                 where b.gebruiker_id = g.id and b.soort = 'onbeschikbaar' and b.status in ('goedgekeurd', 'wacht')
                   and b.datum_start <= v_tot and coalesce(b.datum_eind, b.datum_start) >= v_van), '[]'::jsonb),
        'gemeld', coalesce((select jsonb_agg(jsonb_build_object(
                    'van', greatest(b.datum_start, v_van), 'tot', least(coalesce(b.datum_eind, b.datum_start), v_tot)))
                  from public.beschikbaarheid b
                 where b.gebruiker_id = g.id and b.soort = 'beschikbaar' and b.status = 'goedgekeurd'
                   and b.datum_start <= v_tot and coalesce(b.datum_eind, b.datum_start) >= v_van), '[]'::jsonb))
        order by g.naam)
      from public.gebruikers g
     where (coalesce(g.vestiging, 'NL') = 'NL'
            or (g.tweede_vestiging = 'NL' and (g.tweede_tot is null or g.tweede_tot >= v_van)))
       and g.gearchiveerd_op is null and coalesce(g.goedgekeurd, false)
       and (g.uit_dienst_op is null or g.uit_dienst_op >= v_van)), '[]'::jsonb),
    'trucks', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'label', t.label, 'soort', t.soort,
                  'apk', t.apk_vervaldatum, 'kenteken', coalesce(t.kenteken, '')) order by t.volgorde, t.label)
                from public.trucks t where coalesce(t.vestiging, 'NL') = 'NL'), '[]'::jsonb)
  ) into r;
  return r;
end $$;

create or replace function public.bord_puzzel_definitief(p_sleutel text, p_token text, p_ops jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id uuid := public.bord_check(p_sleutel);
        v_nu date := public.bord_vandaag();
        o jsonb; v_t text; v_klus uuid; v_wie uuid; v_shift uuid; v_truck uuid; v_txt text;
        v_naam text; v_n int := 0; v_map jsonb := '{}'::jsonb; v_doel int;
        k record;
begin
  if not public.bord_sessie_ok(v_id, p_token) then
    return jsonb_build_object('ok', false, 'fout', 'sessie');
  end if;
  if p_ops is null or jsonb_typeof(p_ops) <> 'array' or jsonb_array_length(p_ops) = 0 then
    return jsonb_build_object('ok', true, 'toegepast', 0);
  end if;
  if jsonb_array_length(p_ops) > 300 then
    return jsonb_build_object('ok', false, 'fout', 'db', 'tekst', 'Te veel wijzigingen in één keer.');
  end if;

  begin
    for o in select * from jsonb_array_elements(p_ops) loop
      v_t := o->>'t';
      v_klus := nullif(o->>'klus', '')::uuid;
      v_wie := nullif(o->>'wie', '')::uuid;
      v_shift := nullif(o->>'shift', '')::uuid;

      if v_klus is not null then
        select kl.id, kl.naam, coalesce(kl.datum_eind, kl.datum) as eind, kl.personeel_nodig,
               kl.vestiging, kl.kraam_id into k
          from public.klussen kl where kl.id = v_klus;
        if k.id is null or k.vestiging <> 'NL' or k.kraam_id is not null then
          raise exception 'Deze klus hoort niet bij de planning van Nederland.';
        end if;
        if k.eind < v_nu then raise exception 'De klus "%" is al geweest.', k.naam; end if;
        if v_shift is not null and not exists (select 1 from public.klus_shifts s where s.id = v_shift and s.klus_id = v_klus) then
          raise exception 'Een shift van "%" bestaat niet meer. Laad het scherm opnieuw.', k.naam;
        end if;
      elsif v_t <> 'truck_nieuw' then
        raise exception 'Bij een wijziging ontbreekt de klus.';
      end if;

      if v_t = 'plek' then
        v_doel := least(greatest(coalesce((o->>'nodig')::int, 0), 0), 99);
        if v_shift is not null then
          update public.klus_shifts set personeel_nodig = greatest(coalesce(personeel_nodig, 0), v_doel)
           where id = v_shift and coalesce(personeel_nodig, 0) < v_doel;
        else
          update public.klussen set personeel_nodig = greatest(coalesce(personeel_nodig, 0), v_doel)
           where id = v_klus and coalesce(personeel_nodig, 0) < v_doel;
        end if;

      elsif v_t = 'eraf' then
        delete from public.klus_gebruikers where klus_id = v_klus and gebruiker_id = v_wie;

      elsif v_t = 'erbij' then
        select g.naam into v_naam from public.gebruikers g
         where g.id = v_wie and g.gearchiveerd_op is null and coalesce(g.goedgekeurd, false);
        if v_naam is null then raise exception 'Deze persoon is niet (meer) in te plannen.'; end if;
        if exists (select 1 from public.klus_gebruikers where klus_id = v_klus and gebruiker_id = v_wie) then
          update public.klus_gebruikers set shift_id = v_shift
           where klus_id = v_klus and gebruiker_id = v_wie and shift_id is distinct from v_shift;
        else
          if coalesce(k.personeel_nodig, 0) > 0 and coalesce(public.klus_open_plekken(v_klus), 0) <= 0 then
            raise exception '"%" is vol. Zet er eerst een plek bij.', k.naam;
          end if;
          insert into public.klus_gebruikers (klus_id, gebruiker_id, shift_id) values (v_klus, v_wie, v_shift);
        end if;

      elsif v_t = 'los_erbij' then
        v_txt := left(btrim(regexp_replace(coalesce(o->>'naam', ''), '\s+', ' ', 'g')), 60);
        if v_txt = '' then raise exception 'Een losse kracht heeft een naam nodig.'; end if;
        if coalesce(k.personeel_nodig, 0) > 0 and coalesce(public.klus_open_plekken(v_klus), 0) <= 0 then
          raise exception '"%" is vol. Zet er eerst een plek bij.', k.naam;
        end if;
        insert into public.klus_losse_personen (klus_id, naam, shift_id) values (v_klus, v_txt, v_shift);

      elsif v_t = 'los_eraf' then
        delete from public.klus_losse_personen where id = nullif(o->>'id', '')::uuid and klus_id = v_klus;

      elsif v_t = 'truck_nieuw' then
        v_txt := left(btrim(regexp_replace(coalesce(o->>'label', ''), '\s+', ' ', 'g')), 40);
        if v_txt = '' then raise exception 'Een nieuwe truck of stand heeft een naam nodig.'; end if;
        insert into public.trucks (label, color, soort, vestiging, volgorde, notitie)
        values (v_txt, '#64748B', 'aanhanger', 'NL',
                (select coalesce(max(volgorde), 0) + 1 from public.trucks),
                'Toegevoegd op het kantoorbord')
        returning id into v_truck;
        v_map := v_map || jsonb_build_object(coalesce(o->>'tmp', ''), v_truck);

      elsif v_t in ('truck_erbij', 'truck_eraf') then
        v_txt := coalesce(o->>'truck', '');
        if v_map ? v_txt then v_truck := (v_map->>v_txt)::uuid; else v_truck := nullif(v_txt, '')::uuid; end if;
        if not exists (select 1 from public.trucks t where t.id = v_truck and coalesce(t.vestiging, 'NL') = 'NL') then
          raise exception 'Deze truck bestaat niet (meer).';
        end if;
        if v_t = 'truck_erbij' then
          insert into public.klus_trucks (klus_id, truck_id) values (v_klus, v_truck) on conflict do nothing;
        else
          delete from public.klus_trucks where klus_id = v_klus and truck_id = v_truck;
        end if;

      else
        raise exception 'Onbekende wijziging (%).', coalesce(v_t, '?');
      end if;
      v_n := v_n + 1;
    end loop;
  exception when others then
    return jsonb_build_object('ok', false, 'fout', 'db', 'tekst', sqlerrm);
  end;

  update public.bord_sessies set geldig_tot = now() + interval '5 minutes'
   where token_hash = public.bord_hash(p_token) and apparaat_id = v_id;
  return jsonb_build_object('ok', true, 'toegepast', v_n);
end $$;

revoke all on function public.bord_verleng(text, text), public.bord_puzzel(text, text, date, date),
  public.bord_puzzel_definitief(text, text, jsonb) from public;
grant execute on function public.bord_verleng(text, text), public.bord_puzzel(text, text, date, date),
  public.bord_puzzel_definitief(text, text, jsonb) to anon, authenticated;
