import test from "node:test";
import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { PGlite } from "@electric-sql/pglite";
import {
  GOLD_STRATEGY,
  goldDecision,
  marketStatus,
} from "../lib/gold-market.js";

const MINUTE = 60000;
const ADMIN = "00000000-0000-4000-8000-000000000001";
const MEMBER = "00000000-0000-4000-8000-000000000002";

async function database(t) {
  const db = new PGlite();
  t.after(() => db.close());
  await db.exec(`create schema auth;
    create table auth.users(id uuid primary key);
    create role anon; create role authenticated; create role service_role bypassrls;
    grant usage on schema public to anon,authenticated,service_role;
    create schema vault;
    create table vault.decrypted_secrets(name text,decrypted_secret text);
    insert into vault.decrypted_secrets values('wetagold_site_origin','https://site.example.test'),('wetagold_cron_secret','fixture-cron'),('xgold_telegram_group_id','-1001');
    create schema net;
    create table net._http_response(id bigint primary key,status_code integer,timed_out boolean,content text,headers jsonb default '{}');
    create table net.requests(id bigint generated always as identity,url text,headers jsonb);
    create function net.http_get(url text,params jsonb default '{}',headers jsonb default '{}',timeout_milliseconds integer default 1000) returns bigint language sql as $$insert into net.requests(url,headers) values(url,headers) returning id;$$;`);
  const dir = new URL("../supabase/migrations/", import.meta.url);
  for (const name of (await readdir(dir))
    .filter((x) => /^\d{3}_.*\.sql$/.test(x))
    .sort()) {
    await db.exec(await readFile(new URL(name, dir), "utf8"));
  }
  await db.query("insert into auth.users values($1),($2)", [ADMIN, MEMBER]);
  await db.query(
    "insert into wg_profiles(id,email,role,quota,expires_at,telegram_chat_id) values($1,'admin@example.test','admin',0,null,null),($2,'member@example.test','member',10,now()+interval '1 day','123')",
    [ADMIN, MEMBER],
  );
  await db.query("select wg_market_config($1,true)", [ADMIN]);
  return db;
}

function buildOct29BreakoutHistory(end, { sell = false } = {}) {
  const count = 481;
  const rows = [];
  for (let i = 0; i < count; i++) {
    const age = count - 1 - i;
    let price = 4000 + i * 0.1;
    if (age === 0) price = 4000 + (count - 2) * 0.1 + 0.15;
    if (sell) price = 8100 - price;
    rows.push({
      at: end - age * MINUTE + 1000,
      price: Number(price.toFixed(2)),
    });
  }
  return rows;
}

test("Restored Oct 29-30 strategy executes M15 EMA8/21 + M1 20-candle breakout with 3 equal targets (1R/2R/3R) and exact SQL parity", async (t) => {
  const end = Math.floor(Date.now() / MINUTE) * MINUTE;
  assert.equal(
    GOLD_STRATEGY.id,
    "sampled-m15-8-21-m1-breakout-20-rolling5h-v2",
  );

  for (const sell of [false, true]) {
    const db = await database(t);
    const quotes = buildOct29BreakoutHistory(end, { sell });
    const latest = quotes.at(-1);
    const jsPlan = goldDecision(quotes, latest);
    assert.equal(
      jsPlan.strategy,
      "sampled-m15-8-21-m1-breakout-20-rolling5h-v2",
    );
    assert.equal(jsPlan.reason, "ready", `Expected ready for sell=${sell}`);
    assert.equal(jsPlan.decision.direction, sell ? "sell" : "buy");
    assert.equal(
      jsPlan.decision.targets.length,
      3,
      "Must ALWAYS emit 3 targets",
    );

    const risk = Number(
      Math.abs(jsPlan.decision.entry - jsPlan.decision.stop).toFixed(2),
    );
    const sign = sell ? -1 : 1;
    assert.deepEqual(jsPlan.decision.targets, [
      Number((jsPlan.decision.entry + sign * risk * 1).toFixed(2)),
      Number((jsPlan.decision.entry + sign * risk * 2).toFixed(2)),
      Number((jsPlan.decision.entry + sign * risk * 3).toFixed(2)),
    ]);

    for (const q of quotes) {
      await db.query(
        "insert into wg_market_quotes(quote_at,price) values($1,$2)",
        [new Date(q.at).toISOString(), q.price],
      );
    }
    const sqlPlan = (
      await db.query("select wg_market_cloud_plan($1,$2) as plan", [
        new Date(latest.at).toISOString(),
        latest.price,
      ])
    ).rows[0].plan;
    assert.deepEqual(
      sqlPlan,
      jsPlan,
      `SQL plan must exactly match JS plan (sell=${sell})`,
    );

    const claim = (await db.query("select wg_market_claim() as c")).rows[0].c;
    const committed = (
      await db.query(
        "select wg_market_commit($1,$2::jsonb,$3::jsonb,'-1001') as r",
        [
          claim.lease,
          JSON.stringify({
            at: new Date(latest.at).toISOString(),
            price: latest.price,
          }),
          JSON.stringify({ ...jsPlan, tracking: null, signalId: null }),
        ],
      )
    ).rows[0].r;
    assert.equal(committed.reason, "active_position");
    const outbox = (await db.query("select destination from wg_outbox")).rows;
    assert.equal(outbox.length, 2);
  }
});

test("Restored Oct 29-30 MT5 OHLC planner emits exact 3 targets (1R/2R/3R) and volatility/0.1% stop on live MT5 bars", async (t) => {
  const db = await database(t);
  const nowSec = Math.floor(Date.now() / 60000) * 60;
  for (let i = 0; i < 480; i++) {
    const age = 480 - i;
    const tSec = nowSec - age * 60;
    const close = Number((3650 + i * 0.1).toFixed(2));
    const open = Number((close - 0.1).toFixed(2));
    const high = Number((close + 0.15).toFixed(2));
    const low = Number((open - 0.15).toFixed(2));
    await db.query(
      "insert into wg_mt5_signal_bars(symbol,server,time,open,high,low,close,observed_ms) values($1,$2,$3,$4,$5,$6,$7,$8)",
      ["xauusd.s", "VTMarkets-Demo", tSec, open, high, low, close, Date.now()],
    );
  }
  await db.query("update wg_mt5_source set server='VTMarkets-Demo' where id=1");
  await db.query(
    "insert into wg_mt5_feed(id,symbol,server,bid,ask,quote_ms,observed_ms) values(1,'xauusd.s','VTMarkets-Demo',3698.0,3698.2,$1,$2)",
    [Date.now(), Date.now()],
  );
  const mt5Plan = (await db.query("select wg_mt5_market_plan() as p")).rows[0]
    .p;
  assert.equal(mt5Plan.reason, "ready", `Got: ${JSON.stringify(mt5Plan)}`);
  assert.equal(mt5Plan.strategy, "mt5-m15-8-21-m1-breakout-20-rolling5h-v2");
  assert.equal(mt5Plan.decision.direction, "buy");
  assert.equal(mt5Plan.decision.targets.length, 3);
  const risk = Number(
    Math.abs(mt5Plan.decision.entry - mt5Plan.decision.stop).toFixed(2),
  );
  assert.equal(risk, 3.7);
  assert.deepEqual(mt5Plan.decision.targets, [
    Number((mt5Plan.decision.entry + risk * 1).toFixed(2)),
    Number((mt5Plan.decision.entry + risk * 2).toFixed(2)),
    Number((mt5Plan.decision.entry + risk * 3).toFixed(2)),
  ]);
  const tick = (await db.query("select wg_mt5_market_tick('-1001') as t"))
    .rows[0].t;
  assert.equal(tick.reason, "active_position");

  const status = marketStatus(
    {
      enabled: true,
      priceSource: "mt5",
      last_quote_at: new Date().toISOString(),
      last_price: 3698,
    },
    Date.now(),
  );
  assert.equal(status.strategy, "mt5-m15-8-21-m1-breakout-20-rolling5h-v2");
});

test("wg_market_poll uses MT5 only and never calls gold-api when strict_mt5 is true", async (t) => {
  const db = await database(t);
  await db.query("update wg_mt5_source set strict_mt5=true where id=1");
  await db.query("select wg_market_poll()");
  const reqs = (await db.query("select url from net.requests")).rows;
  assert.equal(
    reqs.filter((r) => String(r.url).includes("gold-api.com")).length,
    0,
  );
  const state = (
    await db.query("select reason, last_error from wg_market_state where id=1")
  ).rows[0];
  assert.equal(state.reason, "awaiting_mt5");
  assert.equal(state.last_error, "MT5_OFFLINE");
});
