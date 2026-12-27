-- ============================================================
--  payload-watch.sql -- a standing guard on what the app costs.
--
--  WHY: the 60s refresh loop pulled results_all for the whole season. That
--  view is cumulative, so the payload grew every week -- 20 kB in week 2,
--  276 kB by week 17 -- while the poll rate stayed constant. It never
--  errored and never got slow. Nothing in this project watched it.
--
--  It measures BOTH halves of the cost, because measuring only one is how
--  the first diagnosis of the Dec 2026 outage went wrong: payload size per
--  refresh, AND the actual PostgREST request rate from pg_stat_statements.
--  Egress is the product of the two; a guard on either alone misleads.
--
--  NOTE: this sees PostgREST only. Auth, Storage and Realtime egress do not
--  appear here. Supabase -> Settings -> Usage remains the authority.
--
--  Runs in pg_cron, inside Postgres, so it keeps working even when the API
--  gateway is restricted -- as it did throughout the Dec 2026 outage.
-- ============================================================

create table if not exists public.payload_watch (
  id                  bigserial primary key,
  measured_at         timestamptz not null default now(),
  season              int    not null,
  week                int    not null,
  bytes_per_refresh   bigint not null,     -- one full refresh(), all queries
  rest_calls_total    bigint,              -- cumulative pgrst calls, for deltas
  refreshes_per_day   numeric(10,1),       -- derived from the delta
  est_mb_per_day      numeric(10,2),       -- the two multiplied
  worst_case_gb_month numeric(8,2) not null,  -- if one tab polled 60s nonstop
  status              text   not null check (status in ('ok','watch','over','first')),
  detail              jsonb  not null
);
create index if not exists payload_watch_measured_at_idx
  on public.payload_watch (measured_at desc);

create or replace function public.jsonb_payload_bytes(q text)
returns bigint language plpgsql security definer set search_path = public as $$
declare b bigint;
begin
  execute format('select coalesce(sum(octet_length(to_jsonb(t)::text)),0) from (%s) t', q) into b;
  return coalesce(b, 0);
end $$;

create or replace function public.measure_refresh_payload()
returns public.payload_watch
language plpgsql security definer set search_path = public, extensions, pg_catalog as $$
declare
  s int; w int; total bigint; det jsonb; nq int;
  calls_now bigint; prev public.payload_watch;
  d_calls numeric; d_days numeric; rpd numeric; mbd numeric;
  gb numeric; st text; out_row public.payload_watch;
begin
  select max(season) into s from public.games;
  if s is null then return null; end if;
  select max(week) into w from public.games where season = s;

  -- KEEP IN SYNC with refresh() in docs/app.js. A query added there and not
  -- here makes this guard silently under-report.
  with q(name, sql) as (values
    ('games',               format('select * from public.games where season=%s and week=%s', s, w)),
    ('picks',               format('select * from public.picks where season=%s and week=%s', s, w)),
    ('tiebreakers',         format('select * from public.tiebreakers where season=%s and week=%s', s, w)),
    ('week_pick_counts',    format('select * from public.week_pick_counts(%s,%s)', s, w)),
    ('results_all',         format('select user_id,game_id,week,result,missed from public.results_all where season=%s and week=%s', s, w)),
    ('player_season_stats', format('select * from public.player_season_stats where season=%s', s)),
    ('season_standings',    format('select * from public.season_standings where season=%s', s)),
    ('weekly_results',      format('select * from public.weekly_results where season=%s', s)),
    ('week_winners',        format('select * from public.week_winners where season=%s', s)),
    ('week_status',         format('select * from public.week_status where season=%s', s))
  ), m as (select name, public.jsonb_payload_bytes(sql) as bytes from q)
  select sum(bytes), jsonb_object_agg(name, bytes), count(*) into total, det, nq from m;

  -- Actual request volume. Counters reset on their own, so a negative delta
  -- means a reset and we just skip the rate this round.
  select coalesce(sum(calls),0) into calls_now
    from pg_stat_statements where query like '%pgrst_source%';

  select * into prev from public.payload_watch order by measured_at desc limit 1;

  if prev.id is not null and prev.rest_calls_total is not null then
    d_calls := calls_now - prev.rest_calls_total;
    d_days  := extract(epoch from (now() - prev.measured_at)) / 86400.0;
    if d_calls >= 0 and d_days > 0 then
      rpd := round((d_calls / d_days) / nq, 1);            -- refreshes, not queries
      mbd := round((rpd * total) / 1e6, 2);
    end if;
  end if;

  gb := round((total::numeric * 1440 * 30) / 1e9, 2);      -- pessimistic bound

  st := case
          when rpd is null                then 'first'     -- no baseline yet
          when mbd * 30 >= 5000           then 'over'
          when mbd * 30 >= 2500           then 'watch'
          when gb >= 5                    then 'watch'     -- cheap now, fragile
          else 'ok'
        end;

  insert into public.payload_watch
    (season, week, bytes_per_refresh, rest_calls_total, refreshes_per_day,
     est_mb_per_day, worst_case_gb_month, status, detail)
  values (s, w, total, calls_now, rpd, mbd, gb, st, det)
  returning * into out_row;

  if st in ('watch','over') then
    raise warning 'payload_watch: % kB/refresh x %/day = % MB/day (%)',
      round(total/1024.0), coalesce(rpd,0), coalesce(mbd,0), st;
  end if;

  return out_row;
end $$;

create or replace view public.payload_watch_latest as
select measured_at, season, week,
       round(bytes_per_refresh/1024.0, 1) as kb_per_refresh,
       refreshes_per_day, est_mb_per_day,
       round(est_mb_per_day * 30 / 1000.0, 2) as est_gb_per_month,
       worst_case_gb_month, status,
       case status
         when 'first' then 'Baseline taken. Rates appear from the next reading.'
         when 'ok'    then 'Fine -- measured usage is well inside the 5 GB cap.'
         when 'watch' then 'Worth a look: past half the cap, or cheap only because nobody is using it.'
         when 'over'  then 'On track to exhaust the 5 GB cap this month.'
       end as reading,
       detail
  from public.payload_watch
 order by measured_at desc limit 1;

revoke all on public.payload_watch        from anon, authenticated;
revoke all on public.payload_watch_latest from anon, authenticated;
revoke all on function public.measure_refresh_payload()  from public, anon, authenticated;
revoke all on function public.jsonb_payload_bytes(text)  from public, anon, authenticated;

select cron.unschedule('payload-watch')
 where exists (select 1 from cron.job where jobname = 'payload-watch');
select cron.schedule('payload-watch', '17 9 * * *', $job$select public.measure_refresh_payload();$job$);
