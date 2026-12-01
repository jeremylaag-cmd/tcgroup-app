-- Factuurnummers: eigen reeks per markt, met de marktcode in het nummer (1 december 2026).
-- De teller stond al per vestiging, maar het nummer was voor elke markt TCG-<jaar>-<nr>
-- en facturen.nummer is uniek over alles. Liverpool begon bij 0001 en botste met Manchester.
-- Manchester houdt zijn bestaande formaat; andere markten krijgen TCG-<code>-<jaar>-<nr>,
-- bv. TCG-LPL-2026-0001.
create or replace function public.volgend_factuurnummer(p_vestiging text, p_jaar integer)
 returns text
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_n int;
begin
  insert into public.factuur_nummers (vestiging, jaar, laatste) values (p_vestiging, p_jaar, 0)
  on conflict (vestiging, jaar) do nothing;
  update public.factuur_nummers set laatste = laatste + 1
   where vestiging = p_vestiging and jaar = p_jaar
   returning laatste into v_n;
  return 'TCG-' || case when p_vestiging = 'MCR' then '' else p_vestiging || '-' end
         || p_jaar::text || '-' || lpad(v_n::text, 4, '0');
end $function$;
