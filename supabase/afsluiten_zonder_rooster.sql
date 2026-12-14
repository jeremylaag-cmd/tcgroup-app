-- Afsluiten ook op een dag zonder rooster (14 december 2026)
--
-- Bram: Beni (manager Parijs) kon de dagen niet meer afsluiten; hij zag alleen de laatste
-- afgesloten dag. Oorzaak: mgr_afsluit_overzicht gaf alleen dagen waarop iemand op een
-- shift stond. Beni staat doordeweeks alleen, dus die dagen ontbraken (7 t/m 12 december).
-- Bram: "ook gelijk aanpassen voor liverpool ... en ook voor manchester!"
--
-- Nu telt een dag ook mee als de kraam in het seizoen zit en die dag niet dicht is
-- (kraam_uitzonderingen.dicht). Geldt voor alle markten. Het venster blijft vandaag en de
-- zeven dagen ervoor. mgr_dag_afsluiten en het scherm werkten al met een dag zonder mensen.

select public._fn_vervang('public.mgr_afsluit_overzicht()'::regprocedure,
  $o$and exists (select 1 from public.klus_shifts s join public.klus_gebruikers kg on kg.shift_id = s.id where s.klus_id = kl.id)$o$,
  $n$and (exists (select 1 from public.klus_shifts s join public.klus_gebruikers kg on kg.shift_id = s.id where s.klus_id = kl.id)
          or (kl.datum between k.seizoen_start and k.seizoen_eind
              and not exists (select 1 from public.kraam_uitzonderingen u where u.kraam_id = k.id and u.datum = kl.datum and u.dicht)))$n$, false);
