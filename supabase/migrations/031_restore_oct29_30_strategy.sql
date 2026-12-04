-- Restore the exact live October 29 & 30 strategy (sampled-m15-8-21-m1-breakout-20-rolling5h-v2)
-- for both Cloud quotes and VT Markets MT5 feed:
-- 1. M15 EMA 8 / EMA 21 trend alignment.
-- 2. M1 20-candle breakout on completed minutes (without 3-rebound or EMA21 pullback).
-- 3. Stop Distance = ceil(max(volatility * 3, entry * 0.001) * 100) / 100.
-- 4. Always 3 equal Targets: 1R, 2R, 3R (entry +/- distance * 1, 2, 3).
begin;
select pg_advisory_xact_lock(910726431);
select pg_advisory_xact_lock(910726432);

create or replace function public.wg_market_cloud_plan(p_at timestamptz, p_price numeric) returns jsonb
language plpgsql security definer set search_path=public as $$
declare coverage jsonb; cutoff timestamptz:=date_trunc('minute',p_at); prices double precision[]; trends double precision[];
  fast double precision; slow double precision;
  n integer; i integer; vol double precision:=0;
  buy boolean:=false; sell boolean:=false; direction text; why text;
  entry numeric; dist numeric; sign integer; stop_val numeric; goals numeric[];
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
    n:=coalesce(cardinality(prices),0);
    if n<21 then
      why:='no_setup';
    else
      for i in (n-19)..n loop
        vol:=vol+abs(prices[i]-prices[i-1]);
      end loop;
      vol:=vol/20.0;
      buy:=(fast>slow and trends[cardinality(trends)]>fast and prices[n]>(select max(v) from unnest(prices[n-20:n-1]) v) and p_price>=prices[n]);
      sell:=(fast<slow and trends[cardinality(trends)]<fast and prices[n]<(select min(v) from unnest(prices[n-20:n-1]) v) and p_price<=prices[n]);
      if (not buy and not sell) or vol<=0 then
        why:='no_setup';
      else
        direction:=case when buy then 'buy' else 'sell' end;
        sign:=case when buy then 1 else -1 end;
        entry:=round(p_price,2);
        dist:=(ceil(greatest(vol*3.0::double precision,entry::double precision*0.001::double precision)*100.0::double precision)/100.0)::numeric;
        stop_val:=round(entry-sign*dist,2);
        goals:=array[round(entry+sign*dist,2),round(entry+sign*dist*2,2),round(entry+sign*dist*3,2)];
        if least(stop_val,goals[1],goals[2],goals[3])<=0 then
          why:='no_setup';
        else
          why:='ready';
        end if;
      end if;
    end if;
  end if;
  return jsonb_build_object('strategy','sampled-m15-8-21-m1-breakout-20-rolling5h-v2','reason',why,'progress',(coverage->>'observed')::integer,'window',coverage,
    'decision',case when why='ready' then jsonb_build_object('at',extract(epoch from cutoff)::bigint*1000,'direction',direction,'entry',entry,'stop',stop_val,'targets',to_jsonb(goals)) else null end);
end; $$;

create or replace function public.wg_market_commit(p_lease uuid, p_quote jsonb, p_plan jsonb, p_group_chat text default null) returns jsonb
language plpgsql security definer set search_path=public as $$
declare m wg_market_state; s wg_signals; u wg_profiles; actor uuid;
  qt timestamptz; px numeric; existing numeric; plan jsonb; track jsonb;
  decision_at timestamptz; e numeric; sl numeric; goals numeric[]; goal integer; event_id bigint;
  recipients integer:=0; loss numeric; why text; duplicate boolean:=false;
  strategy text; coverage jsonb; rolling boolean; structure jsonb;
begin
  perform pg_advisory_xact_lock(910726431);
  perform set_config('wetagold.market_worker','on',true);
  select * into m from wg_market_state where id=1 for update;
  if p_lease is null or m.lease is null or m.lease_until is null or m.lease is distinct from p_lease or m.lease_until<clock_timestamp() then raise exception 'WG: انتهت مهلة عامل السوق.'; end if;
  qt:=(p_quote->>'at')::timestamptz; px:=(p_quote->>'price')::numeric;
  if qt is null or px is null or px<=0 or px>=1000000 or qt<clock_timestamp()-interval '90 seconds' or qt>clock_timestamp()+interval '5 seconds' or qt<m.last_quote_at then raise exception 'WG: قراءة سوق غير صالحة أو قديمة.'; end if;
  select price into existing from wg_market_quotes where quote_at=qt;
  if found then
    if existing<>px then raise exception 'WG: قراءتان متعارضتان لنفس وقت المصدر.'; end if;
    duplicate:=(m.last_quote_at is not distinct from qt);
  else insert into wg_market_quotes(quote_at,price) values(qt,px); end if;
  strategy:=coalesce(p_plan->>'strategy','sampled-m15-8-21-m1-breakout-20-rolling5h-v2');
  if strategy not in ('sampled-m15-8-21-m1-breakout-20-v1','sampled-m15-8-21-m1-breakout-20-rolling5h-v2','sampled-m15-8-21-m1-structure-v3','sampled-m15-8-21-m1-pullback-structure-v4') then
    raise exception 'WG: استراتيجية سوق غير معروفة.';
  end if;
  rolling:=strategy in ('sampled-m15-8-21-m1-breakout-20-rolling5h-v2','sampled-m15-8-21-m1-structure-v3','sampled-m15-8-21-m1-pullback-structure-v4');
  if rolling then coverage:=wg_market_window(qt); end if;
  why:=case when p_plan->>'reason' in ('warming_up','history_gap','recent_gap','no_setup','no_structure','poor_reward','ready') then p_plan->>'reason' else 'warming_up' end;
  if not duplicate and m.signal_id is not null then
    select * into s from wg_signals where id=m.signal_id for update;
    if s.status<>'open' then
      update wg_market_state set signal_id=null,last_exit_at=clock_timestamp(),loss_used=loss_used+0.5 where id=1;
    else
      track:=p_plan->'tracking';
      if (p_plan->>'signalId')::bigint is distinct from s.id or track is null or jsonb_typeof(track)<>'object' then raise exception 'WG: خطة متابعة غير مطابقة.'; end if;
      if qt-m.last_quote_at>interval '90 seconds' then
        track:=jsonb_build_object('status','unresolved','targetsHit',s.targets_hit,'reason','data_gap','loss',0.5);
      end if;
      if coalesce(track->>'status','') not in ('open','target','stopped','unresolved') or coalesce((track->>'targetsHit')::integer,-1) not between s.targets_hit and cardinality(s.targets) or coalesce(track->>'reason','') not in ('observing','observed_target','observed_stop','data_gap','time_limit') or ((track->>'status'='target') is distinct from ((track->>'targetsHit')::integer=cardinality(s.targets))) then raise exception 'WG: انتقال متابعة غير صالح.'; end if;
      update wg_signals set market_observed_at=qt,market_observed_price=px,market_resolution=track->>'reason' where id=s.id;
      for goal in s.targets_hit+1..(track->>'targetsHit')::integer loop
        if (s.direction='buy' and px<s.targets[goal]) or (s.direction='sell' and px>s.targets[goal]) then raise exception 'WG: لم يُرصد عبور الهدف.'; end if;
        update wg_signals set targets_hit=goal,status=case when goal=cardinality(targets) then 'target' else 'open' end where id=s.id;
      end loop;
      if track->>'status'='stopped' then
        if (s.direction='buy' and px>s.stop) or (s.direction='sell' and px<s.stop) then raise exception 'WG: لم يُرصد عبور الوقف.'; end if;
        update wg_signals set status='stopped' where id=s.id;
      elsif track->>'status'='unresolved' then
        update wg_signals set status='unresolved' where id=s.id;
      end if;
      if track->>'status'<>'open' then
        loss:=case when track->>'status'='stopped' then 0.5*greatest(1,abs(px-s.entry)/abs(s.entry-s.stop)) when track->>'status'='unresolved' then 0.5 else 0 end;
        update wg_market_state set signal_id=null,last_exit_at=clock_timestamp(),loss_used=loss_used+loss where id=1;
        insert into wg_audit(actor_id,action,subject) values(s.author_id,'market.'||(track->>'status'),s.id::text);
      end if;
    end if;
  end if;
  if m.signal_id is null then
    if not m.enabled then why:='disabled';
    elsif (select paused from wg_settings where id=1) then why:='paused';
    elsif m.last_exit_at>clock_timestamp()-interval '15 minutes' then why:='cooldown';
    elsif exists(select 1 from wg_signals where status in ('open','pending') and (status='open' or expires_at>now())) then why:='active_position';
    elsif not duplicate and p_plan->'decision' is not null and jsonb_typeof(p_plan->'decision')='object' then
      plan:=p_plan->'decision'; decision_at:=to_timestamp((plan->>'at')::numeric/1000);
      if decision_at is null or decision_at<>date_trunc('minute',qt) or decision_at<=m.last_decision_at or (not rolling and coalesce((p_plan->>'progress')::integer,0)<330) then raise exception 'WG: وقت أو تهيئة القرار غير صحيح.'; end if;
      if rolling and (why<>'ready' or p_plan->'window' is distinct from coverage or
        coalesce((p_plan->>'progress')::integer,-1)<>(coverage->>'observed')::integer or
        (coverage->>'observed')::integer<295 or (coverage->>'recent')::integer<>30 or
        (coverage->>'maxGapMs')::numeric>180000 or (coverage->>'recentMaxGapMs')::numeric>90000 or
        (coverage->>'trendBars')::integer<21) then raise exception 'WG: بيانات نافذة القرار غير مكتملة أو غير مطابقة.'; end if;
      e:=(plan->>'entry')::numeric; sl:=(plan->>'stop')::numeric;
      if jsonb_typeof(plan->'targets')<>'array' or jsonb_array_length(plan->'targets') not between 1 and 3 then raise exception 'WG: أهداف آلية غير صالحة.'; end if;
      if strategy='sampled-m15-8-21-m1-breakout-20-rolling5h-v2' and jsonb_array_length(plan->'targets')<>3 then raise exception 'WG: أهداف آلية غير صالحة.'; end if;
      select array_agg(value::numeric order by ordinal) into goals from jsonb_array_elements_text(plan->'targets') with ordinality as x(value,ordinal);
      if plan->>'direction' not in ('buy','sell') or e is null or sl is null or abs(e-px)>0.011 or sl<=0 or sl>=1000000 or (strategy in ('sampled-m15-8-21-m1-breakout-20-v1','sampled-m15-8-21-m1-breakout-20-rolling5h-v2') and abs(e-sl)<e*0.00099) or not wg_targets_valid(plan->>'direction',e,goals[cardinality(goals)],goals) or (plan->>'direction'='buy' and sl>=e) or (plan->>'direction'='sell' and sl<=e) then raise exception 'WG: مستويات آلية غير صالحة.'; end if;
      if strategy in ('sampled-m15-8-21-m1-structure-v3','sampled-m15-8-21-m1-pullback-structure-v4') then
        structure:=wg_market_structure(qt,plan->>'direction',e);
        if structure->>'reason'<>'ready' or (structure->'decision'->>'stop')::numeric is distinct from sl or structure->'decision'->'targets' is distinct from to_jsonb(goals) then raise exception 'WG: مستويات الدعم والمقاومة غير مطابقة للسوق المسجّل.'; end if;
      end if;
      select id into actor from wg_profiles where role='admin' and active and not must_change_password;
      if actor is null then raise exception 'WG: حساب المدير غير متاح.'; end if;
      insert into wg_signals(request_id,symbol,direction,entry,stop,target,targets,reference_price,quote_at,status,opened_at,author_id,telegram_group_chat_id,market_strategy,market_resolution,market_observed_at,market_observed_price,risk_reference_pct,market_levels)
        values((case when strategy='sampled-m15-8-21-m1-breakout-20-rolling5h-v2' then 'goldapi-v2-' when strategy='sampled-m15-8-21-m1-pullback-structure-v4' then 'goldapi-v4-' when strategy='sampled-m15-8-21-m1-structure-v3' then 'goldapi-v3-' else 'goldapi-v1-' end)||extract(epoch from decision_at)::bigint,'GOLDAPI:XAUUSD',plan->>'direction',e,sl,goals[cardinality(goals)],goals,px,qt,'open',clock_timestamp(),actor,p_group_chat,strategy,'observing',qt,px,0.5,structure->'decision'->'levelsBasis') returning * into s;
      select id into event_id from wg_signal_events where signal_id=s.id and kind='publish';
      for u in select * from wg_profiles where role='member' and active and not must_change_password and expires_at>now() and used<quota order by id for update loop
        insert into wg_allocations(user_id,signal_id) values(u.id,s.id);
        update wg_profiles set used=used+1 where id=u.id;
        if u.telegram_chat_id is not null then insert into wg_outbox(signal_id,event_id,user_id,destination) values(s.id,event_id,u.id,u.telegram_chat_id); end if;
        recipients:=recipients+1;
      end loop;
      if nullif(p_group_chat,'') is not null then insert into wg_outbox(signal_id,event_id,destination) values(s.id,event_id,p_group_chat); end if;
      update wg_market_state set signal_id=s.id,last_decision_at=decision_at where id=1;
      insert into wg_audit(actor_id,action,subject) values(actor,'market.publish',s.id::text);
      why:='active_position';
    end if;
  elsif m.signal_id is not null then why:='active_position';
  end if;
  update wg_market_state set lease=null,lease_until=null,last_quote_at=qt,last_price=px,last_error=null,
    progress_minutes=case when rolling then (coverage->>'observed')::integer else greatest(0,least(coalesce((p_plan->>'progress')::integer,0),330)) end,
    analysis=coalesce(coverage,'{}'::jsonb),reason=why where id=1;
  delete from wg_market_quotes where quote_at<clock_timestamp()-interval '7 days';
  return jsonb_build_object('duplicate',duplicate,'reason',why,'recipients',recipients);
end; $$;

create or replace function public.wg_mt5_market_plan() returns jsonb
language plpgsql security definer set search_path=public as $$
declare f wg_mt5_feed; cfg wg_mt5_source; cutoff bigint;
  closes double precision[]; trends double precision[];
  fast double precision; slow double precision;
  n integer; i integer; recent_obs integer;
  vol double precision:=0; buy boolean:=false; sell boolean:=false;
  direction text; entry numeric; dist numeric; sign integer; stop_val numeric; goals numeric[];
  why text:='awaiting_mt5';
begin
  select * into cfg from wg_mt5_source where id=1;
  select * into f from wg_mt5_feed where id=1;
  if cfg.server is null or f.symbol is distinct from cfg.symbol or f.server is distinct from cfg.server or
     f.quote_ms<floor(extract(epoch from clock_timestamp())*1000)-15000 or f.quote_ms>floor(extract(epoch from clock_timestamp())*1000)+5000 or f.received_at<clock_timestamp()-interval '15 seconds' or f.quote_ms is null then
    return jsonb_build_object('reason',why,'decision',null);
  end if;
  cutoff:=floor(f.quote_ms/60000.0)::bigint*60;
  select array_agg(close::double precision order by time),
         count(*) filter (where time>=cutoff-300*60 and time<cutoff)
    into closes, recent_obs
    from wg_mt5_signal_bars where symbol=cfg.symbol and server=cfg.server and time>=cutoff-480*60 and time<cutoff;
  n:=coalesce(cardinality(closes),0);
  if coalesce(recent_obs,0)<295 or n<21 then return jsonb_build_object('reason','warming_up','decision',null); end if;
  with b as (select floor(time/900.0)::bigint bucket,(array_agg(close order by time desc))[1] close from wg_mt5_signal_bars where symbol=cfg.symbol and server=cfg.server and time>=cutoff-480*60 and time<cutoff group by 1 having count(*)=15)
  select array_agg(close::double precision order by bucket) into trends from b;
  if coalesce(cardinality(trends),0)<21 then return jsonb_build_object('reason','warming_up','decision',null); end if;
  fast:=wg_market_ema(trends,8); slow:=wg_market_ema(trends,21);
  for i in (n-19)..n loop
    vol:=vol+abs(closes[i]-closes[i-1]);
  end loop;
  vol:=vol/20.0;
  buy:=(fast>slow and trends[cardinality(trends)]>fast and closes[n]>(select max(v) from unnest(closes[n-20:n-1]) v) and round(f.ask,2)>=closes[n]);
  sell:=(fast<slow and trends[cardinality(trends)]<fast and closes[n]<(select min(v) from unnest(closes[n-20:n-1]) v) and round(f.bid,2)<=closes[n]);
  if (not buy and not sell) or vol<=0 then
    return jsonb_build_object('reason','no_setup','decision',null);
  end if;
  direction:=case when buy then 'buy' else 'sell' end;
  sign:=case when buy then 1 else -1 end;
  entry:=round(case when buy then f.ask else f.bid end,2);
  dist:=(ceil(greatest(vol*3.0::double precision,entry::double precision*0.001::double precision)*100.0::double precision)/100.0)::numeric;
  stop_val:=round(entry-sign*dist,2);
  goals:=array[round(entry+sign*dist,2),round(entry+sign*dist*2,2),round(entry+sign*dist*3,2)];
  if least(stop_val,goals[1],goals[2],goals[3])<=0 then
    return jsonb_build_object('reason','no_setup','decision',null);
  end if;
  return jsonb_build_object('reason','ready','strategy','mt5-m15-8-21-m1-breakout-20-rolling5h-v2','decision',jsonb_build_object('at',cutoff*1000,'direction',direction,'entry',entry,'stop',stop_val,'targets',to_jsonb(goals)));
end; $$;

create or replace function public.wg_mt5_market_tick(p_group text default null) returns jsonb
language plpgsql security invoker set search_path=public as $$
declare m wg_market_state; f wg_mt5_feed; s wg_signals; plan jsonb; d jsonb; why text; goals numeric[]; actor uuid; u wg_profiles; ev bigint; px numeric; hit integer; last_at timestamptz; recipients integer:=0;
begin
  perform pg_advisory_xact_lock(910726431);
  perform pg_advisory_xact_lock(910726432);
  perform set_config('wetagold.market_worker','on',true);
  select * into m from wg_market_state where id=1 for update;
  select * into f from wg_mt5_feed where id=1;
  plan:=wg_mt5_market_plan(); why:=plan->>'reason';
  if why='awaiting_mt5' then
    update wg_market_state set last_attempt_at=clock_timestamp(),reason=why,last_error='MT5_OFFLINE',lease=null,lease_until=null where id=1;
    return jsonb_build_object('ok',true,'reason',why,'source','MT5:xauusd.s');
  end if;
  last_at:=to_timestamp(f.quote_ms/1000.0);
  if m.last_quote_at is not null and last_at<=m.last_quote_at then return jsonb_build_object('ok',true,'duplicate',true,'reason',m.reason); end if;
  if m.signal_id is not null then
    select * into s from wg_signals where id=m.signal_id for update;
    if s.status='open' then
      px:=case when s.direction='buy' then f.bid else f.ask end; hit:=s.targets_hit;
      if m.last_quote_at is not null and last_at-m.last_quote_at>interval '90 seconds' then
        update wg_signals set status='unresolved',market_resolution='data_gap' where id=s.id;
      else
        update wg_signals set market_observed_at=last_at,market_observed_price=px,market_resolution='observing' where id=s.id;
        if (s.direction='buy' and px<=s.stop) or (s.direction='sell' and px>=s.stop) then
          update wg_signals set status='stopped',market_resolution='observed_stop' where id=s.id;
        else
          while hit<cardinality(s.targets) and ((s.direction='buy' and px>=s.targets[hit+1]) or (s.direction='sell' and px<=s.targets[hit+1])) loop
            hit:=hit+1; update wg_signals set targets_hit=hit,status=case when hit=cardinality(targets) then 'target' else 'open' end,market_resolution='observed_target' where id=s.id;
          end loop;
          if hit<cardinality(s.targets) and clock_timestamp()-s.opened_at>=interval '120 minutes' then update wg_signals set status='unresolved',market_resolution='time_limit' where id=s.id; end if;
        end if;
      end if;
    end if;
    select * into s from wg_signals where id=m.signal_id;
    if s.status<>'open' then update wg_market_state set signal_id=null,last_exit_at=clock_timestamp() where id=1; end if;
    why:='active_position';
  elsif not m.enabled then why:='disabled';
  elsif (select paused from wg_settings where id=1) then why:='paused';
  elsif m.last_exit_at>clock_timestamp()-interval '15 minutes' then why:='cooldown';
  elsif exists(select 1 from wg_signals where status in ('open','pending') and (status='open' or expires_at>now())) then why:='active_position';
  elsif plan->'decision' is not null and jsonb_typeof(plan->'decision')='object' then
    d:=plan->'decision';
    if m.last_decision_at is null or to_timestamp((d->>'at')::numeric/1000)>m.last_decision_at then
      select array_agg(value::numeric order by ord) into goals from jsonb_array_elements_text(d->'targets') with ordinality t(value,ord);
      select id into actor from wg_profiles where role='admin' and active and not must_change_password;
      if actor is null then raise exception 'WG: حساب المدير غير متاح.'; end if;
      insert into wg_signals(request_id,symbol,direction,entry,stop,target,targets,reference_price,quote_at,status,opened_at,author_id,telegram_group_chat_id,market_strategy,market_resolution,market_observed_at,market_observed_price,risk_reference_pct,market_levels)
        values('mt5-v2-'||(d->>'at'),'MT5:xauusd.s',d->>'direction',(d->>'entry')::numeric,(d->>'stop')::numeric,goals[cardinality(goals)],goals,(d->>'entry')::numeric,last_at,'open',clock_timestamp(),actor,p_group,plan->>'strategy','observing',last_at,case when d->>'direction'='buy' then f.bid else f.ask end,0.5,null) returning * into s;
      select id into ev from wg_signal_events where signal_id=s.id and kind='publish';
      for u in select * from wg_profiles where role='member' and active and not must_change_password and expires_at>now() and used<quota order by id for update loop
        insert into wg_allocations(user_id,signal_id) values(u.id,s.id); update wg_profiles set used=used+1 where id=u.id;
        if u.telegram_chat_id is not null then insert into wg_outbox(signal_id,event_id,user_id,destination) values(s.id,ev,u.id,u.telegram_chat_id); end if;
        recipients:=recipients+1;
      end loop;
      if nullif(p_group,'') is not null then insert into wg_outbox(signal_id,event_id,destination) values(s.id,ev,p_group); end if;
      update wg_market_state set signal_id=s.id,last_decision_at=to_timestamp((d->>'at')::numeric/1000) where id=1;
      insert into wg_audit(actor_id,action,subject) values(actor,'market.publish',s.id::text);
      why:='active_position';
    end if;
  end if;
  update wg_market_state set last_attempt_at=clock_timestamp(),last_quote_at=last_at,last_price=f.bid,reason=why,last_error=null,lease=null,lease_until=null,progress_minutes=least(330,(select count(*) from wg_mt5_signal_bars where symbol=f.symbol and server=f.server and time>=floor(f.quote_ms/60000.0)::bigint*60-480*60 and time<floor(f.quote_ms/60000.0)::bigint*60)),analysis=jsonb_build_object('source','MT5:xauusd.s','server',f.server,'strategy','mt5-m15-8-21-m1-breakout-20-rolling5h-v2') where id=1;
  return jsonb_build_object('ok',true,'reason',why,'source','MT5:xauusd.s','recipients',recipients);
end; $$;

revoke all on function public.wg_market_cloud_plan(timestamptz,numeric),public.wg_market_commit(uuid,jsonb,jsonb,text),public.wg_mt5_market_plan(),public.wg_mt5_market_tick(text) from public,anon,authenticated;
grant execute on function public.wg_market_cloud_plan(timestamptz,numeric),public.wg_market_commit(uuid,jsonb,jsonb,text),public.wg_mt5_market_plan(),public.wg_mt5_market_tick(text) to service_role;

notify pgrst,'reload schema';
commit;
