-- Sort code verplicht op Britse markten (Manchester, Liverpool), 1 december 2026.
--
-- 1. mcr_profiel_opslaan: op een Britse vestiging moet de sort code 6 cijfers zijn,
--    anders wordt het profiel niet opgeslagen. Stuurt een (oude) app het veld
--    rekeningnummer of sort code helemaal niet mee (null), dan blijft staan wat er
--    stond: zo kan een verouderde versie ze niet per ongeluk leegmaken.
-- 2. mcr_factuur_maken: zonder sort code van 6 cijfers geen factuur (Britse vestiging).
-- 3. mcr_profiel.klaar_voor_factuur telt de sort code mee.
--
-- De beheerkant (mcr_persoon_gegevens_zetten) is ongewijzigd.

create or replace function public.mcr_profiel_opslaan(p_telefoon text, p_straat text, p_postcode text, p_plaats text, p_iban text, p_utr text, p_nood_naam text, p_nood_tel text, p_shirtmaat text, p_bank_account text default null::text, p_sort_code text default null::text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_uid uuid := public.huidige_gebruiker(); v_land text; v_sort text; v_rek text;
begin
  select coalesce(v.land,'GB'),
         case when p_sort_code is null then g.sort_code
              else nullif(regexp_replace(p_sort_code,'[^0-9]','','g'),'') end,
         case when p_bank_account is null then g.bank_account
              else nullif(regexp_replace(p_bank_account,'[^0-9]','','g'),'') end
    into v_land, v_sort, v_rek
    from public.gebruikers g left join public.vestigingen v on v.code = g.vestiging
   where g.id = v_uid;
  if v_land = 'GB' and coalesce(v_sort,'') !~ '^[0-9]{6}$' then
    raise exception 'Add your sort code: 6 digits, for example 60-16-13. Without it you cannot be paid.' using errcode='P0002';
  end if;
  update public.gebruikers
     set telefoon         = nullif(public.schoon_kort(p_telefoon),''),
         straat           = nullif(public.schoon_kort(p_straat),''),
         postcode         = nullif(public.schoon_kort(p_postcode),''),
         plaats           = nullif(public.schoon_kort(p_plaats),''),
         iban             = nullif(upper(regexp_replace(coalesce(p_iban,''),'[^0-9A-Za-z]','','g')),''),
         bank_account     = v_rek,
         sort_code        = v_sort,
         utr              = nullif(regexp_replace(coalesce(p_utr,''),'[^0-9]','','g'),''),
         noodcontact_naam = nullif(public.schoon_kort(p_nood_naam),''),
         noodcontact_tel  = nullif(public.schoon_kort(p_nood_tel),''),
         shirtmaat        = nullif(public.schoon_kort(p_shirtmaat),'')
   where id = v_uid;
end $function$;

-- mcr_factuur_maken en mcr_profiel: alleen de controle erbij, de rest blijft zoals het is.
do $$
declare v_def text; v_oud text; v_nieuw text;
begin
  v_def := pg_get_functiondef('public.mcr_factuur_maken(uuid)'::regprocedure);
  if strpos(v_def, 'Add your sort code') = 0 then
    v_oud := E'  if v_g.vestiging = ''PAR'' and';
    v_nieuw := E'  if coalesce((select v.land from public.vestigingen v where v.code = v_g.vestiging),''GB'') = ''GB''\n'
            || E'     and coalesce(v_g.sort_code,'''') !~ ''^[0-9]{6}$'' then\n'
            || E'    raise exception ''Add your sort code (6 digits) first, under Me. Without it an invoice cannot be paid.'' using errcode=''P0002'';\n'
            || E'  end if;\n' || v_oud;
    if strpos(v_def, v_oud) = 0 then raise exception 'mcr_factuur_maken: ankerregel niet gevonden'; end if;
    execute replace(v_def, v_oud, v_nieuw);
  end if;

  v_def := pg_get_functiondef('public.mcr_profiel()'::regprocedure);
  if strpos(v_def, 'g.sort_code,'''') ~') = 0 then
    v_oud := E'(public.bank_compleet(g.iban, g.bank_account, g.vestiging) and coalesce(g.straat,'''') <> '''')';
    v_nieuw := E'(public.bank_compleet(g.iban, g.bank_account, g.vestiging) and coalesce(g.straat,'''') <> ''''\n'
            || E'          and (coalesce((select v.land from public.vestigingen v where v.code = g.vestiging),''GB'') <> ''GB''\n'
            || E'               or coalesce(g.sort_code,'''') ~ ''^[0-9]{6}$''))';
    if strpos(v_def, v_oud) = 0 then raise exception 'mcr_profiel: ankerregel niet gevonden'; end if;
    execute replace(v_def, v_oud, v_nieuw);
  end if;
end $$;
