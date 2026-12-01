-- Lock Modified October 30 Strategy permanently:
-- 1. M15 EMA 8/21 trend filter.
-- 2. M1 Smart Pullback to EMA 21 + rebound close past EMA 9 + RSI <= 65 (buy) / >= 35 (sell).
--    (Removes 20-candle breakout, 3-rebound gate, doubled stop, and +$3 stop offset.)
-- 3. October 30 90-minute confirmed pivot SL (1x structure) & structural targets with RR >= 1.2.
begin;
select pg_advisory_xact_lock(910726431);
select pg_advisory_xact_lock(910726432);

create or replace function public.wg_market_ema_series(p_values double precision[], p_length integer) returns double precision[]
language plpgsql immutable set search_path=public as $$
declare n integer:=coalesce(cardinality(p_values),0); out_arr double precision[]; e double precision:=0; i integer;
begin
  if n=0 then return array[]::double precision[]; end if;
  out_arr:=array_fill(null::double precision,array[n]);
  if n<p_length or p_length<1 then return out_arr; end if;
  for i in 1..p_length loop e:=e+p_values[i]; end loop;
  e:=e/p_length;
  out_arr[p_length]:=e;
  for i in p_length+1..n loop
    e:=e+((p_values[i]-e)*2.0)/(p_length+1);
    out_arr[i]:=e;
  end loop;
  return out_arr;
end; $$;

create or replace function public.wg_market_rsi(p_values double precision[], p_period integer default 14) returns double precision
language plpgsql immutable set search_path=public as $$
declare n integer:=coalesce(cardinality(p_values),0); i integer; diff double precision;
  avg_gain double precision:=0; avg_loss double precision:=0;
begin
  if n<=p_period or p_period<1 then return 50.0; end if;
  for i in 2..p_period+1 loop
    diff:=p_values[i]-p_values[i-1];
    if diff>0 then avg_gain:=avg_gain+diff; else avg_loss:=avg_loss-diff; end if;
  end loop;
  avg_gain:=avg_gain/p_period;
  avg_loss:=avg_loss/p_period;
  for i in p_period+2..n loop
    diff:=p_values[i]-p_values[i-1];
    avg_gain:=(avg_gain*(p_period-1)+(case when diff>0 then diff else 0.0 end))/p_period;
    avg_loss:=(avg_loss*(p_period-1)+(case when diff<0 then -diff else 0.0 end))/p_period;
  end loop;
  if avg_loss=0 then return case when avg_gain=0 then 50.0 else 100.0 end; end if;
  return 100.0-100.0/(1.0+avg_gain/avg_loss);
end; $$;

-- Exact October 30 market structure levels (no 2x stop multiplier, no +$3 offset).
create or replace function public.wg_market_structure(p_at timestamptz, p_direction text, p_entry numeric) returns jsonb
language plpgsql security definer set search_path=public as $$
declare points jsonb; pivots jsonb:='[]'; bad bigint[]; c jsonb; p jsonb; anchor jsonb;
  cutoff timestamptz:=date_trunc('minute',p_at); stamp bigint; confirmed bigint;
  n integer; i integer; j integer; valid boolean; lo boolean; hi boolean;
  vol numeric:=0; buffer numeric; stop numeric; risk numeric; target numeric; rr numeric;
  goals jsonb:='[]'; swings jsonb:='[]'; buy boolean:=p_direction='buy'; last_goal numeric;
begin
  if p_at is null or p_direction not in ('buy','sell') or p_entry is null or p_entry<=0 or p_entry<>round(p_entry,2) then return jsonb_build_object('reason','no_structure','decision',null); end if;
  with samples as (
    select quote_at,price,quote_at-lag(quote_at) over(order by quote_at) gap
    from wg_market_quotes where quote_at>=cutoff-interval '480 minutes' and quote_at<cutoff
  ), minutes as (
    select distinct on(date_trunc('minute',quote_at)) date_trunc('minute',quote_at) t,price from samples order by date_trunc('minute',quote_at),quote_at desc
  ) select (select jsonb_agg(jsonb_build_object('time',extract(epoch from t)::bigint*1000,'price',price) order by t) from minutes),
    (select array_agg(distinct extract(epoch from date_trunc('minute',quote_at))::bigint*1000) from samples where gap>interval '90 seconds') into points,bad;
  n:=coalesce(jsonb_array_length(points),0);
  if n<21 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for i in n-20..n-1 loop vol:=vol+abs((points->i->>'price')::numeric-(points->(i-1)->>'price')::numeric); end loop;
  vol:=round(vol/20,8); buffer:=round(greatest(0.02,vol*0.5),8);
  if vol<=0 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for i in 2..n-3 loop
    c:=points->i;stamp:=(c->>'time')::bigint;valid:=true;lo:=true;hi:=true;
    for j in i-2..i+2 loop
      p:=points->j;
      if (p->>'time')::bigint<>stamp+(j-i)*60000 or (p->>'time')::bigint=any(bad) then valid:=false; exit; end if;
      if j<>i then
        if (c->>'price')::numeric>=(p->>'price')::numeric then lo:=false; end if;
        if (c->>'price')::numeric<=(p->>'price')::numeric then hi:=false; end if;
      end if;
    end loop;
    if not valid or not (lo or hi) then continue; end if;
    confirmed:=stamp+180000;
    if exists(select 1 from jsonb_array_elements(points) x where (x->>'time')::bigint>=confirmed and
      ((lo and (x->>'price')::numeric<=(c->>'price')::numeric) or (hi and (x->>'price')::numeric>=(c->>'price')::numeric))) then continue; end if;
    pivots:=pivots||jsonb_build_array(c||jsonb_build_object('confirmedAt',confirmed,'kind',case when lo then 'low' else 'high' end));
  end loop;
  select x into anchor from jsonb_array_elements(pivots) x where x->>'kind'=case when buy then 'low' else 'high' end and
    (x->>'time')::bigint>=extract(epoch from cutoff-interval '90 minutes')::bigint*1000 and
    (case when buy then (x->>'price')::numeric<p_entry else (x->>'price')::numeric>p_entry end) order by (x->>'time')::bigint desc limit 1;
  if anchor is null then return jsonb_build_object('reason','no_structure','decision',null); end if;
  stop:=case when buy then floor(((anchor->>'price')::numeric-buffer)*100)/100 else ceil(((anchor->>'price')::numeric+buffer)*100)/100 end;
  risk:=abs(p_entry-stop);
  if stop<=0 or risk<0.01 or risk>p_entry*0.01 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for p in select x from jsonb_array_elements(pivots) x where x->>'kind'=case when buy then 'high' else 'low' end and
    (case when buy then (x->>'price')::numeric>p_entry else (x->>'price')::numeric<p_entry end)
    order by (case when buy then 1 else -1 end)*(x->>'price')::numeric,(x->>'time')::bigint desc loop
    target:=case when buy then floor(((p->>'price')::numeric-buffer)*100)/100 else ceil(((p->>'price')::numeric+buffer)*100)/100 end;
    if (buy and target<=p_entry) or (not buy and target>=p_entry) or (last_goal is not null and abs(target-last_goal)<greatest(0.02,buffer)) then continue; end if;
    goals:=goals||jsonb_build_array(target);swings:=swings||jsonb_build_array(p);last_goal:=target;
    exit when jsonb_array_length(goals)=3;
  end loop;
  if jsonb_array_length(goals)=0 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  rr:=round(abs((goals->>0)::numeric-p_entry)/risk,8);
  if rr<1.2 then return jsonb_build_object('reason','poor_reward','decision',null); end if;
  return jsonb_build_object('reason','ready','decision',jsonb_build_object('entry',p_entry,'stop',stop,'targets',goals,'levelsBasis',jsonb_build_object('method','confirmed-sampled-pivots-v1','volatility',vol,'buffer',buffer,'stopSwing',anchor,'targetSwings',swings,'firstRewardRisk',rr)));
end; $$;

create or replace function public.wg_market_cloud_plan(p_at timestamptz, p_price numeric) returns jsonb
language plpgsql security definer set search_path=public as $$
declare coverage jsonb; cutoff timestamptz:=date_trunc('minute',p_at); prices double precision[]; trends double precision[];
  fast double precision; slow double precision; m15_bull boolean; m15_bear boolean;
  e9 double precision[]; e21 double precision[]; e50 double precision[]; m1_rsi double precision;
  n integer; direction text; why text; structure jsonb;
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
      e9:=wg_market_ema_series(prices,9);
      e21:=wg_market_ema_series(prices,21);
      e50:=wg_market_ema_series(prices,50);
      m1_rsi:=wg_market_rsi(prices,14);
      if m15_bull and e9[n]>e21[n] and e21[n]>e50[n] and (prices[n-1]<=e21[n-1] or prices[n-2]<=e21[n-2]) and
         prices[n]>prices[n-1] and prices[n]>e9[n] and m1_rsi<=65.0 and p_price>=prices[n] then
        direction:='buy';
      elsif m15_bear and e9[n]<e21[n] and e21[n]<e50[n] and (prices[n-1]>=e21[n-1] or prices[n-2]>=e21[n-2]) and
         prices[n]<prices[n-1] and prices[n]<e9[n] and m1_rsi>=35.0 and p_price<=prices[n] then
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
  strategy:=coalesce(p_plan->>'strategy','sampled-m15-8-21-m1-pullback-structure-v4');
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
      select array_agg(value::numeric order by ordinal) into goals from jsonb_array_elements_text(plan->'targets') with ordinality as x(value,ordinal);
      if plan->>'direction' not in ('buy','sell') or e is null or sl is null or abs(e-px)>0.011 or sl<=0 or sl>=1000000 or not wg_targets_valid(plan->>'direction',e,goals[cardinality(goals)],goals) or (plan->>'direction'='buy' and sl>=e) or (plan->>'direction'='sell' and sl<=e) then raise exception 'WG: مستويات آلية غير صالحة.'; end if;
      if strategy in ('sampled-m15-8-21-m1-structure-v3','sampled-m15-8-21-m1-pullback-structure-v4') then
        structure:=wg_market_structure(qt,plan->>'direction',e);
        if structure->>'reason'<>'ready' or (structure->'decision'->>'stop')::numeric is distinct from sl or structure->'decision'->'targets' is distinct from to_jsonb(goals) then raise exception 'WG: مستويات الدعم والمقاومة غير مطابقة للسوق المسجّل.'; end if;
      end if;
      select id into actor from wg_profiles where role='admin' and active and not must_change_password;
      if actor is null then raise exception 'WG: حساب المدير غير متاح.'; end if;
      insert into wg_signals(request_id,symbol,direction,entry,stop,target,targets,reference_price,quote_at,status,opened_at,author_id,telegram_group_chat_id,market_strategy,market_resolution,market_observed_at,market_observed_price,risk_reference_pct,market_levels)
        values((case when strategy='sampled-m15-8-21-m1-pullback-structure-v4' then 'goldapi-v4-' when strategy='sampled-m15-8-21-m1-structure-v3' then 'goldapi-v3-' when rolling then 'goldapi-v2-' else 'goldapi-v1-' end)||extract(epoch from decision_at)::bigint,'GOLDAPI:XAUUSD',plan->>'direction',e,sl,goals[cardinality(goals)],goals,px,qt,'open',clock_timestamp(),actor,p_group_chat,strategy,'observing',qt,px,0.5,structure->'decision'->'levelsBasis') returning * into s;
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

create or replace function public.wg_market_claim() returns jsonb
language plpgsql security definer set search_path=public as $$
declare m wg_market_state; l uuid; samples jsonb; position jsonb;
begin
  if exists(select 1 from wg_market_poller where id=1 and enabled) then return null; end if;
  select * into m from wg_market_state where id=1 for update;
  if m.lease_until>clock_timestamp() or m.last_attempt_at>clock_timestamp()-interval '29 seconds' then return null; end if;
  l:=gen_random_uuid();
  update wg_market_state set lease=l,lease_until=clock_timestamp()+interval '60 seconds',last_attempt_at=clock_timestamp() where id=1;
  select coalesce(jsonb_agg(jsonb_build_object('at',floor(extract(epoch from q.quote_at)*1000),'price',q.price) order by q.quote_at),'[]'::jsonb)
    into samples from wg_market_quotes q where q.quote_at>=clock_timestamp()-interval '9 hours';
  select to_jsonb(s) into position from wg_signals s where s.id=m.signal_id;
  return jsonb_build_object('lease',l,'state',to_jsonb(m)-'lease'-'lease_until','quotes',samples,'signal',position);
end; $$;

create or replace function public.wg_market_cloud_quote(p_payload jsonb) returns jsonb
language plpgsql security definer set search_path=public as $$
declare m wg_market_state; s wg_signals; qt timestamptz; px numeric; prior numeric; l uuid;
  plan jsonb; tracking jsonb; hit integer; why text; status text; group_id text;
begin
  perform pg_advisory_xact_lock(910726431);
  select * into m from wg_market_state where id=1 for update;
  if m.lease_until>clock_timestamp() then return jsonb_build_object('skipped',true); end if;
  if jsonb_typeof(p_payload) is distinct from 'object' or p_payload->>'symbol' is distinct from 'XAU' or p_payload->>'currency' is distinct from 'USD' or (p_payload->>'exchangeRate')::numeric is distinct from 1 or
    jsonb_typeof(p_payload->'price') is distinct from 'number' or jsonb_typeof(p_payload->'updatedAt') is distinct from 'string' or coalesce(p_payload->>'updatedAt','')!~ '(Z|[+]00:00)$' then raise exception 'GOLD_QUOTE_INVALID'; end if;
  qt:=(p_payload->>'updatedAt')::timestamptz; px:=(p_payload->>'price')::numeric;
  if qt is null or px is null or px<=0 or px>=1000000 or qt<clock_timestamp()-interval '90 seconds' or qt>clock_timestamp()+interval '5 seconds' or qt<m.last_quote_at then raise exception 'GOLD_QUOTE_STALE'; end if;
  update wg_market_state set last_attempt_at=clock_timestamp() where id=1;
  if qt=m.last_quote_at then
    if px<>m.last_price then raise exception 'GOLD_QUOTE_CONFLICT'; end if;
    return jsonb_build_object('duplicate',true);
  end if;
  select price into prior from wg_market_quotes where quote_at=qt;
  if found and prior<>px then raise exception 'GOLD_QUOTE_CONFLICT'; end if;
  insert into wg_market_quotes(quote_at,price) values(qt,px) on conflict do nothing;
  if m.signal_id is null and m.enabled and not (select paused from wg_settings where id=1) and
    (m.last_exit_at is null or m.last_exit_at<=clock_timestamp()-interval '15 minutes') then
    plan:=wg_market_cloud_plan(qt,px);
  else
    plan:=jsonb_build_object('strategy','sampled-m15-8-21-m1-pullback-structure-v4','reason','no_setup','progress',(wg_market_window(qt)->>'observed')::integer,'window',wg_market_window(qt),'decision',null);
  end if;
  if m.signal_id is not null then
    select * into s from wg_signals where id=m.signal_id;
    if s.status='open' then
      hit:=s.targets_hit; why:='observing'; status:='open';
      if qt-m.last_quote_at>interval '90 seconds' then status:='unresolved'; why:='data_gap';
      elsif (s.direction='buy' and px<=s.stop) or (s.direction='sell' and px>=s.stop) then status:='stopped'; why:='observed_stop';
      else
        while hit<cardinality(s.targets) and ((s.direction='buy' and px>=s.targets[hit+1]) or (s.direction='sell' and px<=s.targets[hit+1])) loop hit:=hit+1; end loop;
        if hit=cardinality(s.targets) then status:='target'; why:='observed_target';
        elsif qt-s.opened_at>=interval '120 minutes' then status:='unresolved'; why:='time_limit'; end if;
      end if;
      tracking:=jsonb_build_object('status',status,'targetsHit',hit,'reason',why);
    end if;
  end if;
  plan:=plan||jsonb_build_object('signalId',m.signal_id,'tracking',tracking);
  l:=gen_random_uuid(); update wg_market_state set lease=l,lease_until=clock_timestamp()+interval '60 seconds' where id=1;
  select decrypted_secret into group_id from vault.decrypted_secrets where name='xgold_telegram_group_id';
  return wg_market_commit(l,jsonb_build_object('at',qt,'price',px),plan,group_id);
end; $$;

-- Update MT5 OHLC planner to use the exact same Modified October 30 strategy:
-- M15 EMA 8/21 + M1 EMA21 pullback & EMA9 bounce + RSI <= 65 / >= 35 (NO 20-candle breakout)
-- + 90-minute confirmed unbroken pivots SL (1x structure) & structural targets with RR >= 1.2.
create or replace function public.wg_mt5_structure(p_cutoff bigint, p_symbol text, p_server text, p_direction text, p_entry numeric) returns jsonb
language plpgsql security invoker set search_path=public as $$
declare bars jsonb; pivots jsonb:='[]'; c jsonb; p jsonb; anchor jsonb;
  n integer; i integer; j integer; valid boolean; lo boolean; hi boolean; confirmed bigint;
  vol numeric:=0; buffer numeric; stop numeric; risk numeric; target numeric; rr numeric;
  goals jsonb:='[]'; swings jsonb:='[]'; buy boolean:=p_direction='buy'; last_goal numeric;
begin
  if p_cutoff is null or p_direction not in ('buy','sell') or p_entry is null or p_entry<=0 then
    return jsonb_build_object('reason','no_structure','decision',null);
  end if;
  select jsonb_agg(jsonb_build_object('time',time,'open',open,'high',high,'low',low,'close',close) order by time)
    into bars from wg_mt5_signal_bars where symbol=p_symbol and server=p_server and time>=p_cutoff-480*60 and time<p_cutoff;
  n:=coalesce(jsonb_array_length(bars),0);
  if n<21 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for i in n-20..n-1 loop vol:=vol+abs((bars->i->>'close')::numeric-(bars->(i-1)->>'close')::numeric); end loop;
  vol:=round(vol/20,8); buffer:=round(greatest(0.02,vol*0.5),8);
  if vol<=0 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for i in 2..n-3 loop
    c:=bars->i; valid:=true; lo:=true; hi:=true;
    for j in i-2..i+2 loop
      p:=bars->j;
      if (p->>'time')::bigint<>(c->>'time')::bigint+(j-i)*60 then valid:=false; exit; end if;
      if j<>i then
        if (c->>'low')::numeric>=(p->>'low')::numeric then lo:=false; end if;
        if (c->>'high')::numeric<=(p->>'high')::numeric then hi:=false; end if;
      end if;
    end loop;
    if not valid or not (lo or hi) then continue; end if;
    confirmed:=(c->>'time')::bigint+180;
    if exists(select 1 from jsonb_array_elements(bars) x where (x->>'time')::bigint>=confirmed and
      ((lo and (x->>'low')::numeric<=(c->>'low')::numeric) or (hi and (x->>'high')::numeric>=(c->>'high')::numeric))) then continue; end if;
    pivots:=pivots||jsonb_build_array(jsonb_build_object('time',(c->>'time')::bigint*1000,'confirmedAt',confirmed*1000,'kind',case when lo then 'low' else 'high' end,'price',case when lo then (c->>'low')::numeric else (c->>'high')::numeric end));
  end loop;
  select x into anchor from jsonb_array_elements(pivots) x where x->>'kind'=case when buy then 'low' else 'high' end and
    (x->>'time')::bigint>=(p_cutoff-90*60)*1000 and
    (case when buy then (x->>'price')::numeric<p_entry else (x->>'price')::numeric>p_entry end)
    order by (x->>'time')::bigint desc limit 1;
  if anchor is null then return jsonb_build_object('reason','no_structure','decision',null); end if;
  stop:=case when buy then floor(((anchor->>'price')::numeric-buffer)*100)/100 else ceil(((anchor->>'price')::numeric+buffer)*100)/100 end;
  risk:=abs(p_entry-stop);
  if stop<=0 or risk<0.01 or risk>p_entry*0.01 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  for p in select x from jsonb_array_elements(pivots) x where x->>'kind'=case when buy then 'high' else 'low' end and
    (case when buy then (x->>'price')::numeric>p_entry else (x->>'price')::numeric<p_entry end)
    order by (case when buy then 1 else -1 end)*(x->>'price')::numeric,(x->>'time')::bigint desc loop
    target:=case when buy then floor(((p->>'price')::numeric-buffer)*100)/100 else ceil(((p->>'price')::numeric+buffer)*100)/100 end;
    if (buy and target<=p_entry) or (not buy and target>=p_entry) or (last_goal is not null and abs(target-last_goal)<greatest(0.02,buffer)) then continue; end if;
    goals:=goals||jsonb_build_array(target); swings:=swings||jsonb_build_array(p); last_goal:=target;
    exit when jsonb_array_length(goals)=3;
  end loop;
  if jsonb_array_length(goals)=0 then return jsonb_build_object('reason','no_structure','decision',null); end if;
  rr:=round(abs((goals->>0)::numeric-p_entry)/risk,8);
  if rr<1.2 then return jsonb_build_object('reason','poor_reward','decision',null); end if;
  return jsonb_build_object('reason','ready','decision',jsonb_build_object('entry',p_entry,'stop',stop,'targets',goals,'levelsBasis',jsonb_build_object('method','confirmed-sampled-pivots-v1','volatility',vol,'buffer',buffer,'stopSwing',anchor,'targetSwings',swings,'firstRewardRisk',rr)));
end; $$;

create or replace function public.wg_mt5_market_plan() returns jsonb
language plpgsql security invoker set search_path=public as $$
declare f wg_mt5_feed; cfg wg_mt5_source; cutoff bigint;
  opens double precision[]; highs double precision[]; lows double precision[]; closes double precision[]; trends double precision[];
  fast double precision; slow double precision; m15_bull boolean; m15_bear boolean;
  e9 double precision[]; e21 double precision[]; e50 double precision[]; m1_rsi double precision;
  n integer; direction text; entry numeric; structure jsonb; why text:='awaiting_mt5';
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
  e9:=wg_market_ema_series(closes,9);
  e21:=wg_market_ema_series(closes,21);
  e50:=wg_market_ema_series(closes,50);
  m1_rsi:=wg_market_rsi(closes,14);
  if m15_bull and e9[n]>e21[n] and e21[n]>e50[n] and lows[n]<=e21[n] and closes[n]>e9[n] and closes[n]>opens[n] and m1_rsi<=65.0 and f.bid>=closes[n] then
    direction:='buy';
  elsif m15_bear and e9[n]<e21[n] and e21[n]<e50[n] and highs[n]>=e21[n] and closes[n]<e9[n] and closes[n]<opens[n] and m1_rsi>=35.0 and f.ask<=closes[n] then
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
        values('mt5-v4-'||(d->>'at'),'MT5:xauusd.s',d->>'direction',(d->>'entry')::numeric,(d->>'stop')::numeric,goals[cardinality(goals)],goals,(d->>'entry')::numeric,last_at,'open',clock_timestamp(),actor,p_group,plan->>'strategy','observing',last_at,case when d->>'direction'='buy' then f.bid else f.ask end,0.5,d->'levelsBasis') returning * into s;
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
  update wg_market_state set last_attempt_at=clock_timestamp(),last_quote_at=last_at,last_price=f.bid,reason=why,last_error=null,lease=null,lease_until=null,progress_minutes=least(330,(select count(*) from wg_mt5_signal_bars where symbol=f.symbol and server=f.server and time>=floor(f.quote_ms/60000.0)::bigint*60-480*60 and time<floor(f.quote_ms/60000.0)::bigint*60)),analysis=jsonb_build_object('source','MT5:xauusd.s','server',f.server,'strategy','mt5-m15-8-21-m1-pullback-structure-v4') where id=1;
  return jsonb_build_object('ok',true,'reason',why,'source','MT5:xauusd.s','recipients',recipients);
end; $$;

create or replace function public.wg_market_poll() returns void
language plpgsql security definer set search_path=public as $$
declare p wg_market_poller; response record; payload jsonb; origin text; secret text; group_id text; backoff integer; retry text; mt5_fresh boolean:=false;
begin
  if not pg_try_advisory_xact_lock(910726434) then return; end if;
  select * into p from wg_market_poller where id=1 for update;
  if not p.enabled then return; end if;
  select exists(
    select 1 from wg_mt5_source cfg join wg_mt5_feed f on f.id=1
    where cfg.server is not null and f.symbol=cfg.symbol and f.server=cfg.server and f.received_at>=clock_timestamp()-interval '15 seconds'
  ) into mt5_fresh;
  if mt5_fresh then
    select decrypted_secret into group_id from vault.decrypted_secrets where name='xgold_telegram_group_id';
    perform wg_mt5_market_tick(group_id);
  else
    if p.request_id is not null then
      select r.status_code,r.timed_out,r.content,coalesce(to_jsonb(r)->'headers','{}'::jsonb) headers into response from net._http_response r where r.id=p.request_id;
      if found then
        begin
          if response.status_code<>200 or response.timed_out or response.content is null or octet_length(response.content)>16384 then raise exception 'GOLD_HTTP_ERROR'; end if;
          payload:=response.content::jsonb; perform wg_market_cloud_quote(payload);
          update wg_market_poller set last_processed_at=clock_timestamp(),last_error=null,request_id=null where id=1;
        exception when others then
          backoff:=case when response.status_code in (401,403) then 60 else 15 end;
          retry:=coalesce(response.headers->>'retry-after',response.headers->>'Retry-After');
          if response.status_code=429 and retry~'^[0-9]{1,5}$' then backoff:=greatest(15,least(3600,retry::integer)); end if;
          update wg_market_poller set last_error='GOLD_CLOUD_SOURCE_UNAVAILABLE',request_id=null,next_poll_at=clock_timestamp()+make_interval(secs=>backoff) where id=1;
          perform wg_market_cloud_failure('GOLD_CLOUD_SOURCE_UNAVAILABLE');
        end;
      elsif p.requested_at<clock_timestamp()-interval '12 seconds' then
        update wg_market_poller set request_id=null,last_error='GOLD_CLOUD_TIMEOUT',next_poll_at=clock_timestamp()+interval '15 seconds' where id=1;
        perform wg_market_cloud_failure('GOLD_CLOUD_TIMEOUT');
      end if;
    end if;
    select * into p from wg_market_poller where id=1;
    if p.request_id is null and (p.next_poll_at is null or p.next_poll_at<=clock_timestamp()) then
      update wg_market_poller set request_id=net.http_get(url:='https://api.gold-api.com/price/XAU',headers:='{"Accept":"application/json"}'::jsonb,timeout_milliseconds:=8000),requested_at=clock_timestamp(),next_poll_at=clock_timestamp()+interval '3 seconds' where id=1;
    end if;
  end if;
  if not (select telegram_paused from wg_settings where id=1) and exists(select 1 from wg_outbox where state='pending' and next_at<=clock_timestamp()) and
    (p.telegram_request_id is null or exists(select 1 from net._http_response where id=p.telegram_request_id) or p.telegram_requested_at<clock_timestamp()-interval '25 seconds') then
    select decrypted_secret into origin from vault.decrypted_secrets where name='wetagold_site_origin';
    select decrypted_secret into secret from vault.decrypted_secrets where name='wetagold_cron_secret';
    if origin is not null and secret is not null then
      update wg_market_poller set telegram_request_id=net.http_get(url:=origin||'/api/jobs/telegram',headers:=jsonb_build_object('Authorization','Bearer '||secret),timeout_milliseconds:=20000),telegram_requested_at=clock_timestamp() where id=1;
    end if;
  end if;
end; $$;

revoke all on function public.wg_market_ema_series(double precision[],integer),public.wg_market_rsi(double precision[],integer),public.wg_mt5_structure(bigint,text,text,text,numeric) from public,anon,authenticated;
grant execute on function public.wg_market_ema_series(double precision[],integer),public.wg_market_rsi(double precision[],integer),public.wg_mt5_structure(bigint,text,text,text,numeric) to service_role;
revoke all on function public.wg_market_poll(),public.wg_market_cloud_quote(jsonb),public.wg_market_cloud_plan(timestamptz,numeric),public.wg_market_commit(uuid,jsonb,jsonb,text),public.wg_market_claim(),public.wg_mt5_market_plan(),public.wg_mt5_market_tick(text) from public,anon,authenticated;
grant execute on function public.wg_market_poll(),public.wg_market_cloud_quote(jsonb),public.wg_market_cloud_plan(timestamptz,numeric),public.wg_market_commit(uuid,jsonb,jsonb,text),public.wg_market_claim(),public.wg_mt5_market_plan(),public.wg_mt5_market_tick(text) to service_role;

notify pgrst,'reload schema';
commit;
