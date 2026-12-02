begin;

create or replace function public.wg_market_cloud_plan(p_at timestamptz, p_price numeric) returns jsonb
language plpgsql security definer set search_path=public as $$
declare coverage jsonb; cutoff timestamptz:=date_trunc('minute',p_at); prices double precision[]; trends double precision[];
  fast double precision; slow double precision; m15_bull boolean; m15_bear boolean;
  e21 double precision[]; e50 double precision[]; m1_rsi double precision;
  n integer; i integer; k integer; diff_sum double precision:=0; diff_count integer:=0; zone double precision;
  touched_buy boolean:=false; touched_sell boolean:=false;
  direction text; why text; structure jsonb;
begin
  coverage:=wg_market_window(p_at);
  with samples as materialized (
    select quote_at,price,quote_at-lag(quote_at) over(order by quote_at) gap from wg_market_quotes where quote_at>=cutoff-interval '480 minutes' and quote_at<=p_at
  ), minutes as materialized (
    select distinct on(date_trunc('minute',quote_at)) date_trunc('minute',quote_at) t,price,
      bool_or(coalesce(gap,interval '0 seconds')>interval '90 seconds') over(partition by date_trunc('minute',quote_at)) bad
      from samples where quote_at<cutoff order by date_trunc('minute',quote_at),quote_at desc
  ), bars as (
    select date_bin(interval '15 minutes',t,timestamptz '1970-01-01 00:00:00+00') t,(array_agg(price order by t desc))[1] price
    from minutes group by 1 having count(*)=15 and not bool_or(bad)
  ) select (select array_agg(price::double precision order by t) from minutes where t>=cutoff-interval '5 hours'),
      (select array_agg(price::double precision order by t) from bars) into prices,trends;
  if coalesce(cardinality(trends),0)<21 then why:='warming_up';
  elsif (coverage->>'observed')::integer<295 or (coverage->>'maxGapMs')::numeric>180000 then why:='history_gap';
  elsif (coverage->>'recent')::integer<>30 or (coverage->>'recentMaxGapMs')::numeric>90000 then why:='recent_gap';
  else
    fast:=wg_market_ema(trends,8); slow:=wg_market_ema(trends,21);
    m15_bull:=(fast>slow and trends[cardinality(trends)]>fast);
    m15_bear:=(fast<slow and trends[cardinality(trends)]<fast);
    n:=coalesce(cardinality(prices),0);
    if not (m15_bull or m15_bear) or n<51 then why:='no_setup';
    else
      e21:=wg_market_ema_series(prices,21);
      e50:=wg_market_ema_series(prices,50);
      m1_rsi:=wg_market_rsi(prices,14);
      for i in greatest(2,n-19)..n loop
        diff_sum:=diff_sum+abs(prices[i]-prices[i-1]);
        diff_count:=diff_count+1;
      end loop;
      zone:=greatest(0.25::double precision,case when diff_count>0 then diff_sum/diff_count else 0.0 end);
      for k in greatest(1,n-5)..(n-1) loop
        if prices[k]<=e21[k]+zone then touched_buy:=true; end if;
        if prices[k]>=e21[k]-zone then touched_sell:=true; end if;
      end loop;
      if m15_bull and e21[n]>e50[n] and touched_buy and
         prices[n]>prices[n-1] and prices[n]>e21[n] and m1_rsi<=65.0 and p_price>=prices[n] then
        direction:='buy';
      elsif m15_bear and e21[n]<e50[n] and touched_sell and
         prices[n]<prices[n-1] and prices[n]<e21[n] and m1_rsi>=35.0 and p_price<=prices[n] then
        direction:='sell';
      end if;
      if direction is null then why:='no_setup';
      else
        structure:=wg_market_structure(p_at,direction,round(p_price,2));
        why:=structure->>'reason';
      end if;
    end if;
  end if;
  return jsonb_build_object('strategy','sampled-m15-8-21-m1-pullback-structure-v4','reason',why,'progress',(coverage->>'observed')::integer,'window',coverage,
    'decision',case when why='ready' then structure->'decision'||jsonb_build_object('at',extract(epoch from cutoff)::bigint*1000,'direction',direction) else null end);
end; $$;

create or replace function public.wg_mt5_market_plan() returns jsonb
language plpgsql security definer set search_path=public as $$
declare f wg_mt5_feed; cfg wg_mt5_source; cutoff bigint;
  opens double precision[]; highs double precision[]; lows double precision[]; closes double precision[]; trends double precision[];
  fast double precision; slow double precision; m15_bull boolean; m15_bear boolean;
  e21 double precision[]; e50 double precision[]; m1_rsi double precision;
  n integer; i integer; k integer; diff_sum double precision:=0; diff_count integer:=0; zone double precision;
  touched_buy boolean:=false; touched_sell boolean:=false;
  direction text; entry numeric; structure jsonb; why text:='awaiting_mt5';
begin
  select * into cfg from wg_mt5_source where id=1;
  select * into f from wg_mt5_feed where id=1;
  if cfg.server is null or f.symbol is distinct from cfg.symbol or f.server is distinct from cfg.server or
     f.quote_ms<floor(extract(epoch from clock_timestamp())*1000)-15000 or f.quote_ms>floor(extract(epoch from clock_timestamp())*1000)+5000 or f.received_at<clock_timestamp()-interval '15 seconds' or f.quote_ms is null then
    return jsonb_build_object('reason',why,'decision',null);
  end if;
  cutoff:=floor(f.quote_ms/60000.0)::bigint*60;
  select array_agg(open::double precision order by time), array_agg(high::double precision order by time),
         array_agg(low::double precision order by time), array_agg(close::double precision order by time)
    into opens, highs, lows, closes from wg_mt5_signal_bars where symbol=cfg.symbol and server=cfg.server and time>=cutoff-480*60 and time<cutoff;
  n:=coalesce(cardinality(closes),0);
  if n<315 then return jsonb_build_object('reason','warming_up','decision',null); end if;
  with b as (select floor(time/900.0)::bigint bucket,(array_agg(close order by time desc))[1] close from wg_mt5_signal_bars where symbol=cfg.symbol and server=cfg.server and time>=cutoff-480*60 and time<cutoff group by 1 having count(*)=15)
  select array_agg(close::double precision order by bucket) into trends from b;
  if coalesce(cardinality(trends),0)<21 then return jsonb_build_object('reason','warming_up','decision',null); end if;
  fast:=wg_market_ema(trends,8); slow:=wg_market_ema(trends,21);
  m15_bull:=(fast>slow and trends[cardinality(trends)]>fast);
  m15_bear:=(fast<slow and trends[cardinality(trends)]<fast);
  if not (m15_bull or m15_bear) then return jsonb_build_object('reason','no_setup','decision',null); end if;
  e21:=wg_market_ema_series(closes,21);
  e50:=wg_market_ema_series(closes,50);
  m1_rsi:=wg_market_rsi(closes,14);
  for i in greatest(2,n-19)..n loop
    diff_sum:=diff_sum+abs(closes[i]-closes[i-1]);
    diff_count:=diff_count+1;
  end loop;
  zone:=greatest(0.25::double precision,case when diff_count>0 then diff_sum/diff_count else 0.0 end);
  for k in greatest(1,n-2)..n loop
    if lows[k]<=e21[k]+zone then touched_buy:=true; end if;
    if highs[k]>=e21[k]-zone then touched_sell:=true; end if;
  end loop;
  if m15_bull and e21[n]>e50[n] and touched_buy and closes[n]>opens[n] and closes[n]>e21[n] and m1_rsi<=65.0 and f.bid>=closes[n] then
    direction:='buy';
  elsif m15_bear and e21[n]<e50[n] and touched_sell and closes[n]<opens[n] and closes[n]<e21[n] and m1_rsi>=35.0 and f.ask<=closes[n] then
    direction:='sell';
  else
    return jsonb_build_object('reason','no_setup','decision',null);
  end if;
  entry:=round(case when direction='buy' then f.ask else f.bid end,2);
  structure:=wg_mt5_structure(cutoff,cfg.symbol,cfg.server,direction,entry);
  why:=structure->>'reason';
  if why<>'ready' then return jsonb_build_object('reason',why,'decision',null); end if;
  return jsonb_build_object('reason','ready','strategy','mt5-m15-8-21-m1-pullback-structure-v4','decision',(structure->'decision')||jsonb_build_object('at',cutoff*1000,'direction',direction));
end; $$;

revoke all on function public.wg_market_cloud_plan(timestamptz,numeric),public.wg_mt5_market_plan() from public,anon,authenticated;
grant execute on function public.wg_market_cloud_plan(timestamptz,numeric),public.wg_mt5_market_plan() to service_role;

notify pgrst,'reload schema';
commit;
