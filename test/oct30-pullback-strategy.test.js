import test from "node:test";
import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { PGlite } from "@electric-sql/pglite";
import {
  GOLD_STRATEGY,
  goldDecision,
  marketStatus,
} from "../lib/gold-market.js";
import { structureLevels } from "../lib/market-structure.js";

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

function buildPullbackHistory(end, { sell = false, spikeAtTop = false } = {}) {
  const count = 481;
  const rows = [];
  for (let i = 0; i < count; i++) {
    const age = count - 1 - i;
    let price = 4000 + i * 0.1;
    // Place clean unbroken resistance pivots above 4045 & deeper unbroken support swing at age=25
    if (!spikeAtTop) {
      if (age === 180) price = 4070;
      else if (age === 140) price = 4062;
      else if (age === 100) price = 4058;
      else if (age === 25) price = 4044.0;
      else if (age === 2)
        price = 4044.8; // pullback below EMA21
      else if (age === 1)
        price = 4048.2; // bullish rebound above EMA9 & clearing age=3
      else if (age === 0) price = 4048.4; // live price holds bounce
    } else {
      // Pure straight monotonic rally hitting highest high & RSI > 70 -> breakout trap!
      price = 4000 + i * 0.2;
    }
    if (sell) price = 8100 - price;
    rows.push({
      at: end - age * MINUTE + 1000,
      price: Number(price.toFixed(2)),
    });
  }
  return rows;
}

test("Modified Oct 30 strategy rejects top-breakout spikes and executes pullback + 90-min structure with exact SQL parity", async (t) => {
  const end = Math.floor(Date.now() / MINUTE) * MINUTE;

  // 1. Top-breakout monotonic rally -> MUST be rejected (no_setup)
  const spikeQuotes = buildPullbackHistory(end, { spikeAtTop: true });
  const spikeDecision = goldDecision(spikeQuotes, spikeQuotes.at(-1));
  assert.equal(spikeDecision.reason, "no_setup");
  assert.equal(spikeDecision.decision, null);

  // 2. Pullback to EMA21 + rebound above EMA9 + RSI <= 65 + 90m pivot SL/TP parity (both BUY and SELL)
  for (const sell of [false, true]) {
    const db = await database(t);
    const quotes = buildPullbackHistory(end, { sell });
    const latest = quotes.at(-1);
    const jsPlan = goldDecision(quotes, latest);
    assert.equal(jsPlan.strategy, GOLD_STRATEGY.id);
    assert.equal(jsPlan.reason, "ready", `Expected ready for sell=${sell}`);
    assert.equal(jsPlan.decision.direction, sell ? "sell" : "buy");
    assert.equal(
      jsPlan.decision.levelsBasis.method,
      "confirmed-sampled-pivots-v1",
    );
    assert(jsPlan.decision.levelsBasis.firstRewardRisk >= 1.2);
    assert.equal(
      jsPlan.decision.levelsBasis.stopDistanceMultiplier,
      undefined,
      "Oct 30 must NOT double stop distance",
    );

    // Seed PostgreSQL with exact quotes and verify wg_market_cloud_plan parity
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

    // Verify full end-to-end wg_market_commit works (no MT5_ONLY block)
    const claim = (await db.query("select wg_market_claim() as c")).rows[0].c;
    assert(claim?.lease, "wg_market_claim must return a lease");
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
    assert.equal(outbox.length, 2); // member + group
  }

  // 3. Verify MT5 OHLC planner (wg_mt5_market_plan & wg_mt5_market_tick) uses same Modified Oct 30 pullback + 90m structure
  {
    const db = await database(t);
    const nowSec = Math.floor(Date.now() / 60000) * 60;
    const bars = [];
    for (let i = 0; i < 480; i++) {
      const age = 480 - i;
      const tSec = nowSec - age * 60;
      let close = 4000 + i * 0.1;
      let open = close - 0.1;
      let high = close + 0.15;
      let low = open - 0.15;
      if (age === 180) {
        close = 4070;
        high = 4070.5;
      } else if (age === 140) {
        close = 4062;
        high = 4062.5;
      } else if (age === 100) {
        close = 4058;
        high = 4058.5;
      } else if (age === 25) {
        close = 4044.0;
        low = 4043.5;
      } else if (age === 3) {
        open = 4047.5;
        close = 4046.2;
        high = 4047.7;
        low = 4046.0;
      } else if (age === 2) {
        open = 4046.2;
        close = 4044.6;
        high = 4046.4;
        low = 4044.4;
      } else if (age === 1) {
        // Pullback candle: wick low touches below EMA21 and closes bullishly above EMA9 with RSI <= 65!
        open = 4044.6;
        low = 4044.0;
        close = 4048.5;
        high = 4048.8;
      }
      bars.push({
        symbol: "xauusd.s",
        server: "Bybit-Live-5",
        time: tSec,
        open: Number(open.toFixed(2)),
        high: Number(high.toFixed(2)),
        low: Number(low.toFixed(2)),
        close: Number(close.toFixed(2)),
        observed_ms: Date.now(),
      });
    }
    await db.query("update wg_mt5_source set server='Bybit-Live-5' where id=1");
    await db.query(
      "insert into wg_mt5_feed(id,symbol,server,bid,ask,quote_ms,observed_ms) values(1,'xauusd.s','Bybit-Live-5',4048.6,4048.8,$1,$2)",
      [Date.now(), Date.now()],
    );
    for (const b of bars) {
      await db.query(
        "insert into wg_mt5_signal_bars(symbol,server,time,open,high,low,close,observed_ms) values($1,$2,$3,$4,$5,$6,$7,$8)",
        [
          b.symbol,
          b.server,
          b.time,
          b.open,
          b.high,
          b.low,
          b.close,
          b.observed_ms,
        ],
      );
    }
    const mt5Plan = (await db.query("select wg_mt5_market_plan() as p")).rows[0]
      .p;
    assert.equal(
      mt5Plan.reason,
      "ready",
      `MT5 plan got: ${JSON.stringify(mt5Plan)}`,
    );
    assert.equal(mt5Plan.strategy, "mt5-m15-8-21-m1-pullback-structure-v4");
    assert.equal(mt5Plan.decision.direction, "buy");
    assert.equal(
      mt5Plan.decision.levelsBasis.method,
      "confirmed-sampled-pivots-v1",
    );
    assert(mt5Plan.decision.levelsBasis.firstRewardRisk >= 1.2);
    const tick = (await db.query("select wg_mt5_market_tick('-1001') as t"))
      .rows[0].t;
    assert.equal(tick.reason, "active_position");
  }

  // 4. Also verify marketStatus returns v4 strategy
  const status = marketStatus(
    {
      enabled: true,
      last_quote_at: new Date(end).toISOString(),
      last_price: 4047,
    },
    end + 1000,
  );
  assert.equal(status.strategy, "sampled-m15-8-21-m1-pullback-structure-v4");
  const stStruct = structureLevels(
    buildPullbackHistory(end)
      .slice(0, -1)
      .map((x) => ({ time: x.at, price: x.price })),
    "buy",
    4048.2,
  );
  assert.equal(
    stStruct.decision.levelsBasis.method,
    "confirmed-sampled-pivots-v1",
  );
});

test("Realistic multi-minute pullback into EMA21 zone fires even when M1 EMA9 temporarily dips below EMA21", async (t) => {
  const end = Math.floor(Date.now() / MINUTE) * MINUTE;
  const count = 481;
  const quotes = [];
  for (let i = 0; i < count; i++) {
    const age = count - 1 - i;
    let price = 4000 + i * 0.1;
    if (age === 180) price = 4070;
    else if (age === 140) price = 4062;
    else if (age === 100) price = 4058;
    else if (age === 25) price = 4042.5;
    else if (age === 5) price = 4046.8;
    else if (age === 4) price = 4045.8;
    else if (age === 3) price = 4045.3;
    else if (age === 2) price = 4045.1;
    else if (age === 1) price = 4047.2;
    else if (age === 0) price = 4047.3;
    quotes.push({
      at: end - age * MINUTE + 1000,
      price: Number(price.toFixed(2)),
    });
  }
  const latest = quotes.at(-1);
  const jsPlan = goldDecision(quotes, latest);
  assert.equal(jsPlan.reason, "ready");
  assert.equal(jsPlan.decision.direction, "buy");

  const db = await database(t);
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
  assert.deepEqual(sqlPlan, jsPlan);
});

test("structureLevels and SQL wg_market_structure skip micro-noise pivots under $1.50 risk", async (t) => {
  const end = Math.floor(Date.now() / MINUTE) * MINUTE;
  const quotes = buildPullbackHistory(end).map((q) => {
    const age = Math.round((end - q.at + 1000) / MINUTE);
    if (age === 6) return { ...q, price: 4048.2 };
    if (age === 5) return { ...q, price: 4048.1 };
    if (age === 4) return { ...q, price: 4047.8 };
    if (age === 3) return { ...q, price: 4048.1 };
    if (age === 2) return { ...q, price: 4048.3 };
    if (age === 1) return { ...q, price: 4048.5 };
    if (age === 0) return { ...q, price: 4048.4 };
    return q;
  });
  const latest = quotes.at(-1);
  const jsStruct = structureLevels(
    quotes.slice(0, -1).map((x) => ({
      time: Math.floor(x.at / MINUTE) * MINUTE,
      price: x.price,
    })),
    "buy",
    latest.price,
  );
  assert.equal(jsStruct.reason, "ready");
  assert(
    Math.abs(latest.price - jsStruct.decision.stop) >= 1.5,
    `Stop must be >= $1.50 away, got ${latest.price - jsStruct.decision.stop}`,
  );
  assert(
    Math.abs(jsStruct.decision.targets[0] - latest.price) >= 1.8,
    "TP1 must satisfy >= 1.2 * min $1.50 risk",
  );

  const db = await database(t);
  for (const q of quotes) {
    await db.query(
      "insert into wg_market_quotes(quote_at,price) values($1,$2)",
      [new Date(q.at).toISOString(), q.price],
    );
  }
  const sqlStruct = (
    await db.query("select wg_market_structure($1,'buy',$2) as s", [
      new Date(latest.at).toISOString(),
      latest.price,
    ])
  ).rows[0].s;
  assert.deepEqual(sqlStruct, jsStruct);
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
