begin;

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
    (case when buy then (x->>'price')::numeric<p_entry else (x->>'price')::numeric>p_entry end) and
    (case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end)>0 and
    abs(p_entry-(case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end))>=1.50 and
    abs(p_entry-(case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end))<=p_entry*0.01
    order by (x->>'time')::bigint desc limit 1;
  if anchor is null then return jsonb_build_object('reason','no_structure','decision',null); end if;
  stop:=case when buy then floor(((anchor->>'price')::numeric-buffer)*100)/100 else ceil(((anchor->>'price')::numeric+buffer)*100)/100 end;
  risk:=abs(p_entry-stop);
  if stop<=0 or risk<1.50 or risk>p_entry*0.01 then return jsonb_build_object('reason','no_structure','decision',null); end if;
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
    (case when buy then (x->>'price')::numeric<p_entry else (x->>'price')::numeric>p_entry end) and
    (case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end)>0 and
    abs(p_entry-(case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end))>=1.50 and
    abs(p_entry-(case when buy then floor(((x->>'price')::numeric-buffer)*100)/100 else ceil(((x->>'price')::numeric+buffer)*100)/100 end))<=p_entry*0.01
    order by (x->>'time')::bigint desc limit 1;
  if anchor is null then return jsonb_build_object('reason','no_structure','decision',null); end if;
  stop:=case when buy then floor(((anchor->>'price')::numeric-buffer)*100)/100 else ceil(((anchor->>'price')::numeric+buffer)*100)/100 end;
  risk:=abs(p_entry-stop);
  if stop<=0 or risk<1.50 or risk>p_entry*0.01 then return jsonb_build_object('reason','no_structure','decision',null); end if;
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

revoke all on function public.wg_market_structure(timestamptz,text,numeric),public.wg_mt5_structure(bigint,text,text,text,numeric) from public,anon,authenticated;
grant execute on function public.wg_market_structure(timestamptz,text,numeric),public.wg_mt5_structure(bigint,text,text,text,numeric) to service_role;

notify pgrst,'reload schema';
commit;
