-- mypos_terminals_gezien sneller (6 december 2026)
--
-- Bram kreeg bij Omzet vaak "canceling statement due to statement timeout". De functie
-- deed er bijna 9 seconden over, de grens is 8. Oorzaak: de controle of je een vestiging
-- mag zien (vest_ok, in_actieve_vestiging) werd per transactie uitgevoerd (60.000 keer)
-- in plaats van per vestiging. Nu eerst optellen per terminal, dan één controle per
-- vestiging. De uitkomst is gelijk.

create or replace function public.mypos_terminals_gezien()
returns table(tid text, rekening text, aantal integer, omzet numeric, eerste date, laatste date,
              kraam_id uuid, kraam text, negeren boolean, naam text)
language sql stable security definer set search_path = public as $$
select * from (
  with x as materialized (
    select m.account_id, m.vestiging, m.tid, count(*) n, sum(m.bedrag) som, min(m.dag) eerste, max(m.dag) laatste
      from public.mypos_transacties m group by 1,2,3
  ), v as materialized (
    select d.vestiging, public.vest_ok(d.vestiging) ok, public.in_actieve_vestiging(d.vestiging) actief
      from (select distinct x0.vestiging from x x0) d
  )
  select x.tid, string_agg(distinct a.naam, ', '), sum(x.n)::int, sum(x.som), min(x.eerste), max(x.laatste),
         t.kraam_id, k.naam, coalesce(t.negeren,false), t.naam
    from x
    join v on v.vestiging is not distinct from x.vestiging
    join public.mypos_accounts a on a.id = x.account_id
    left join lateral (select tt.kraam_id, tt.negeren, tt.naam from public.terminals tt
                        where tt.vestiging = x.vestiging and tt.tid = x.tid
                        order by tt.vanaf desc nulls last limit 1) t on true
    left join public.kramen k on k.id = t.kraam_id
   where v.ok and (v.actief
          or not exists (select 1 from public.terminals t2 where t2.tid = x.tid))
   group by x.tid, t.kraam_id, k.naam, t.negeren, t.naam
   order by coalesce(t.negeren,false), (t.kraam_id is null) desc, max(x.laatste) desc
) _r where (public.mag_kraambeheer() and public.mag_omzet_zien())
$$;
