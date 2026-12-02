begin;

alter table public.wg_mt5_source
  add column if not exists strict_mt5 boolean not null default false;

create or replace function public.wg_market_poll() returns void
language plpgsql security definer set search_path=public as $$
declare p wg_market_poller; response record; payload jsonb; origin text; secret text; group_id text; backoff integer; retry text;
  mt5_fresh boolean:=false; strict_mode boolean:=false;
begin
  if not pg_try_advisory_xact_lock(910726434) then return; end if;
  select * into p from wg_market_poller where id=1 for update;
  if not p.enabled then return; end if;
  select exists(
    select 1 from wg_mt5_source cfg join wg_mt5_feed f on f.id=1
    where cfg.server is not null and f.symbol=cfg.symbol and f.server=cfg.server and f.received_at>=clock_timestamp()-interval '15 seconds'
  ), coalesce((select strict_mt5 from wg_mt5_source where id=1), false)
    into mt5_fresh, strict_mode;
  if mt5_fresh or strict_mode then
    select decrypted_secret into group_id from vault.decrypted_secrets where name='xgold_telegram_group_id';
    perform wg_mt5_market_tick(group_id);
    if mt5_fresh then
      update wg_market_poller set last_processed_at=clock_timestamp(),last_error=null,request_id=null where id=1;
    else
      update wg_market_poller set last_error='MT5_OFFLINE',request_id=null where id=1;
    end if;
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

commit;
