-- Huisregels 2026.4 (4 december 2026), voor Manchester, Liverpool en Parijs.
--  * nieuwe paragraaf 6 Breaks (de kraammanager start en stopt de pauzes)
--  * paragraaf 5: te laat inklokken telt dubbel (geldt al sinds 17 november)
--  * de oude paragrafen 6, 7 en 8 worden 7, 8 en 9
-- 2026.3 blijft bewaard (niet actief); iedereen geeft opnieuw akkoord.
do $$
declare r record; t text; n int := 0;
  c_oud5 text := E'- Being 15 minutes late will cost you 15 minutes'' pay.\n';
  c_nieuw5 text := E'- Clocking in late counts double. If you clock in 10 minutes late, your paid time starts 20 minutes after the start of your shift.\n';
  c_breaks text := E'## 6. Breaks\n\n'
    || E'- You can take a break when it is quiet. Always ask your stall manager first.\n'
    || E'- Your stall manager starts your break in the app when you leave and ends it when you are back. This also applies to short breaks, such as a toilet or smoking break.\n'
    || E'- Breaks are unpaid. The exact minutes are taken off your hours.\n'
    || E'- If you leave the stall without asking your stall manager, 15 minutes will be taken off your hours each time.\n'
    || E'- You can see your breaks in the app. If something is not right, tell your stall manager the same day.\n\n';
begin
  for r in select * from public.huisregels h where h.actief and h.taal = 'en' and h.versie = '2026.3' and h.vestiging in ('MCR','LPL','PAR') loop
    if exists (select 1 from public.huisregels x where x.vestiging = r.vestiging and x.taal = r.taal and x.versie = '2026.4') then continue; end if;
    t := r.tekst;
    if position(c_oud5 in t) = 0 or position('## 6. Work clothing & deposit' in t) = 0
       or position('## 7. Cash & leaving' in t) = 0 or position('## 8. Emergencies' in t) = 0 then
      raise exception 'Huisregels %: de tekst is anders dan verwacht, niets aangepast.', r.vestiging;
    end if;
    t := replace(t, c_oud5, c_nieuw5);
    t := replace(t, '## 8. Emergencies', '## 9. Emergencies');
    t := replace(t, '## 7. Cash & leaving', '## 8. Cash & leaving');
    t := replace(t, '## 6. Work clothing & deposit', c_breaks || '## 7. Work clothing & deposit');
    update public.huisregels set actief = false where id = r.id;
    insert into public.huisregels (vestiging, taal, versie, titel, tekst, actief) values (r.vestiging, r.taal, '2026.4', r.titel, t, true);
    n := n + 1;
  end loop;
  if n not in (0, 3) then raise exception 'Huisregels: % van de 3 markten aangepast, verwacht 3.', n; end if;
end $$;

-- De pauzes via de kraammanager gaan in op zaterdag 5 december 2026.
insert into public.vestiging_instellingen (vestiging, sleutel, waarde, omschrijving)
select v, 'pauze_manager_vanaf', '2026-12-05', 'Vanaf deze datum start en stopt de kraammanager de pauzes in de app (echte minuten tellen).'
  from unnest(array['MCR','LPL','PAR']) v
on conflict (vestiging, sleutel) do nothing;
