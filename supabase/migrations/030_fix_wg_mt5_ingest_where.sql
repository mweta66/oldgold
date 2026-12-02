begin;

create or replace function public.wg_mt5_ingest(p_payload jsonb) returns jsonb
language plpgsql security invoker set search_path=public as $$
declare cfg wg_mt5_source; outcome jsonb; b jsonb;
begin
  perform pg_advisory_xact_lock(910726432);
  select * into cfg from wg_mt5_source where id=1 for update;
  if p_payload->>'symbol' is distinct from cfg.symbol or coalesce(length(p_payload->>'server'),0) not between 1 and 128 or
     (cfg.server is not null and p_payload->>'server' is distinct from cfg.server) then
    raise exception 'MT5_SOURCE_MISMATCH';
  end if;
  -- Supabase pg-safeupdate requires an explicit WHERE clause on DELETE.
  if cfg.server is null then
    delete from wg_mt5_feed where id is not null;
  end if;
  outcome:=wg_mt5_ingest_chart_legacy(p_payload);
  if coalesce((outcome->>'skipped')::boolean,false) then return outcome; end if;
  if cfg.server is null then
    update wg_mt5_source set server=p_payload->>'server' where id=1;
  end if;
  for b in select value from jsonb_array_elements(p_payload->'bars') loop
    insert into wg_mt5_signal_bars(symbol,server,time,open,high,low,close,observed_ms)
      values(p_payload->>'symbol',p_payload->>'server',(b->>'time')::bigint,(b->>'open')::numeric,(b->>'high')::numeric,(b->>'low')::numeric,(b->>'close')::numeric,(p_payload->>'observedMs')::bigint)
    on conflict(symbol,server,time) do update set open=excluded.open,high=excluded.high,low=excluded.low,close=excluded.close,observed_ms=excluded.observed_ms where excluded.observed_ms>=wg_mt5_signal_bars.observed_ms;
  end loop;
  delete from wg_mt5_signal_bars where time<floor(extract(epoch from clock_timestamp()-interval '7 days'));
  return outcome;
end; $$;

revoke all on function public.wg_mt5_ingest(jsonb) from public,anon,authenticated;
grant execute on function public.wg_mt5_ingest(jsonb) to service_role;

commit;
