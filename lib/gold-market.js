import { structureLevels } from "./market-structure.js";
// Gold API is a sampled spot reference, not an executable broker bid/ask feed.
export const GOLD_SOURCE = "GOLDAPI:XAUUSD";
export const GOLD_STRATEGY = Object.freeze({
  id: "sampled-m15-8-21-m1-pullback-structure-v4",
  windowMinutes: 300,
  seedMinutes: 480,
  minObservedMinutes: 295,
  recentMinutes: 30,
  historyMaxGapMs: 180000,
  fast: 8,
  slow: 21,
  emaFastM1: 9,
  emaMidM1: 21,
  emaSlowM1: 50,
  rsiPeriod: 14,
  rsiBuyMax: 65,
  rsiSellMin: 35,
  volatility: 20,
  maxHoldMinutes: 120,
  cooldownMinutes: 15,
  maxGapMs: 90000,
});
const MINUTE = 60000;
const failure = (code) =>
  Object.assign(new Error("تعذر التحقق من سعر الذهب؛ لم تُنشأ إشارة بديلة."), {
    status: 503,
    code,
  });

export function parseGoldQuote(data, now = Date.now()) {
  const at =
    typeof data?.updatedAt === "string" ? Date.parse(data.updatedAt) : NaN;
  if (
    data?.symbol !== "XAU" ||
    data?.currency !== "USD" ||
    data?.exchangeRate !== 1 ||
    typeof data.price !== "number" ||
    !Number.isFinite(data.price) ||
    data.price <= 0 ||
    data.price >= 1000000 ||
    !Number.isFinite(at) ||
    !/(?:Z|[+]00:00)$/.test(data.updatedAt) ||
    at > now + 5000 ||
    now - at > GOLD_STRATEGY.maxGapMs
  )
    throw failure("GOLD_QUOTE_INVALID_OR_STALE");
  return { at, price: data.price };
}

export function createGoldMarket({ fetchImpl = fetch, now = Date.now } = {}) {
  return async () => {
    let response;
    try {
      response = await fetchImpl("https://api.gold-api.com/price/XAU", {
        method: "GET",
        redirect: "error",
        headers: { accept: "application/json" },
        signal: AbortSignal.timeout(8000),
      });
    } catch {
      throw failure("GOLD_UNREACHABLE");
    }
    if (!response.ok)
      throw failure(
        response.status === 429 ? "GOLD_RATE_LIMIT" : "GOLD_HTTP_ERROR",
      );
    try {
      const raw = await response.text();
      if (raw.length > 16384) throw new Error();
      return parseGoldQuote(JSON.parse(raw), now());
    } catch (error) {
      if (error.code === "GOLD_QUOTE_INVALID_OR_STALE") throw error;
      throw failure("GOLD_RESPONSE_INVALID");
    }
  };
}

const mean = (values) => values.reduce((a, b) => a + b, 0) / values.length;
const ema = (values, length) => {
  let value = mean(values.slice(0, length));
  for (const next of values.slice(length))
    value += ((next - value) * 2) / (length + 1);
  return value;
};
export function emaSeries(values, length) {
  const out = Array(values.length).fill(null);
  if (values.length < length) return out;
  let value = mean(values.slice(0, length));
  out[length - 1] = value;
  for (let i = length; i < values.length; i++) {
    value += ((values[i] - value) * 2) / (length + 1);
    out[i] = value;
  }
  return out;
}
export function rsiWilder(values, period = 14) {
  if (values.length <= period) return 50;
  let avgGain = 0;
  let avgLoss = 0;
  for (let i = 1; i <= period; i++) {
    const diff = values[i] - values[i - 1];
    if (diff > 0) avgGain += diff;
    else avgLoss -= diff;
  }
  avgGain /= period;
  avgLoss /= period;
  for (let i = period + 1; i < values.length; i++) {
    const diff = values[i] - values[i - 1];
    avgGain = (avgGain * (period - 1) + (diff > 0 ? diff : 0)) / period;
    avgLoss = (avgLoss * (period - 1) + (diff < 0 ? -diff : 0)) / period;
  }
  if (avgLoss === 0) return avgGain === 0 ? 50 : 100;
  return 100 - 100 / (1 + avgGain / avgLoss);
}

// The last OBSERVED reference in each completed minute. Never invent OHLC,
// volume, missing minutes, broker fills, or history preceding activation.
export function sampledCloses(quotes, at) {
  const minutes = new Map();
  const cutoff = Math.floor(at / MINUTE) * MINUTE;
  let previous = -1;
  for (const quote of quotes) {
    if (
      !Number.isSafeInteger(quote.at) ||
      quote.at <= previous ||
      !Number.isFinite(quote.price) ||
      quote.price <= 0
    )
      throw failure("GOLD_HISTORY_INVALID");
    if (quote.at > at) break;
    previous = quote.at;
    if (quote.at < cutoff - GOLD_STRATEGY.seedMinutes * MINUTE) continue;
    if (quote.at >= cutoff) continue;
    minutes.set(Math.floor(quote.at / MINUTE) * MINUTE, quote.price);
  }
  return [...minutes].map(([time, price]) => ({ time, price }));
}

// Modified October 30 strategy:
// M15 EMA8/EMA21 trend + M1 EMA21 pullback & EMA9 bounce with RSI <= 65 / >= 35 guard
// (replaces 20-candle breakout) + October 30 90-min confirmed pivot SL & structural TPs (RR >= 1.2).
export function goldDecision(quotes, quote) {
  const closes = sampledCloses(quotes, quote.at);
  const cutoff = Math.floor(quote.at / MINUTE) * MINUTE;
  const start = cutoff - GOLD_STRATEGY.windowMinutes * MINUTE;
  const recentStart = cutoff - GOLD_STRATEGY.recentMinutes * MINUTE;
  const window = closes.filter((c) => c.time >= start);
  const gaps = [];
  const badMinutes = new Set();
  for (let i = 1; i < quotes.length && quotes[i].at <= quote.at; i++) {
    if (quotes[i - 1].at < cutoff - GOLD_STRATEGY.seedMinutes * MINUTE)
      continue;
    const gap = { at: quotes[i].at, ms: quotes[i].at - quotes[i - 1].at };
    gaps.push(gap);
    if (gap.ms > GOLD_STRATEGY.maxGapMs)
      badMinutes.add(Math.floor(gap.at / MINUTE) * MINUTE);
  }
  const m15 = [];
  for (let i = 0; i + 14 < closes.length; i++) {
    if (closes[i].time % (15 * MINUTE)) continue;
    const bar = closes.slice(i, i + 15);
    if (
      bar.some(
        (c, n) => c.time !== bar[0].time + n * MINUTE || badMinutes.has(c.time),
      )
    )
      continue;
    m15.push(closes[i + 14].price);
    i += 14;
  }
  const stats = {
    observed: window.length,
    recent: window.filter((c) => c.time >= recentStart).length,
    maxGapMs: Math.max(
      0,
      ...gaps.filter((g) => g.at >= start).map((g) => g.ms),
    ),
    recentMaxGapMs: Math.max(
      0,
      ...gaps.filter((g) => g.at >= recentStart).map((g) => g.ms),
    ),
    trendBars: m15.length,
  };
  const result = (reason, decision = null) => ({
    strategy: GOLD_STRATEGY.id,
    reason,
    progress: window.length,
    window: stats,
    decision,
  });
  if (m15.length < GOLD_STRATEGY.slow) return result("warming_up");
  if (
    stats.observed < GOLD_STRATEGY.minObservedMinutes ||
    stats.maxGapMs > GOLD_STRATEGY.historyMaxGapMs
  )
    return result("history_gap");
  if (
    stats.recent < GOLD_STRATEGY.recentMinutes ||
    stats.recentMaxGapMs > GOLD_STRATEGY.maxGapMs
  )
    return result("recent_gap");
  const fast = ema(m15, GOLD_STRATEGY.fast),
    slow = ema(m15, GOLD_STRATEGY.slow);
  const m15Bull = fast > slow && m15.at(-1) > fast;
  const m15Bear = fast < slow && m15.at(-1) < fast;
  if (!m15Bull && !m15Bear) return result("no_setup");

  const prices = window.map((c) => c.price);
  const idx = prices.length - 1;
  if (idx < 50) return result("no_setup");
  const e21 = emaSeries(prices, GOLD_STRATEGY.emaMidM1);
  const e50 = emaSeries(prices, GOLD_STRATEGY.emaSlowM1);
  const m1Rsi = rsiWilder(prices, GOLD_STRATEGY.rsiPeriod);
  const last = window[idx];
  const prev = window[idx - 1];

  let diffSum = 0;
  let diffCount = 0;
  for (let i = Math.max(1, idx - 19); i <= idx; i += 1) {
    diffSum += Math.abs(prices[i] - prices[i - 1]);
    diffCount += 1;
  }
  const zone = Math.max(0.25, diffCount > 0 ? diffSum / diffCount : 0);

  let touchedPullbackBuy = false;
  let touchedPullbackSell = false;
  for (let k = Math.max(0, idx - 5); k <= idx - 1; k += 1) {
    if (prices[k] <= e21[k] + zone) touchedPullbackBuy = true;
    if (prices[k] >= e21[k] - zone) touchedPullbackSell = true;
  }

  const buy =
    m15Bull &&
    e21[idx] > e50[idx] &&
    touchedPullbackBuy &&
    last.price > prev.price &&
    last.price > e21[idx] &&
    m1Rsi <= GOLD_STRATEGY.rsiBuyMax &&
    quote.price >= last.price;
  const sell =
    m15Bear &&
    e21[idx] < e50[idx] &&
    touchedPullbackSell &&
    last.price < prev.price &&
    last.price < e21[idx] &&
    m1Rsi >= GOLD_STRATEGY.rsiSellMin &&
    quote.price <= last.price;
  if (!buy && !sell) return result("no_setup");

  const entry = Math.round(quote.price * 100) / 100;
  const structure = structureLevels(
    closes,
    buy ? "buy" : "sell",
    entry,
    badMinutes,
  );
  if (!structure.decision) return result(structure.reason);
  return result("ready", {
    at: last.time + MINUTE,
    direction: buy ? "buy" : "sell",
    ...structure.decision,
  });
}

export function goldTracking(signal, quote, lastAt) {
  if (!signal || signal.status !== "open") return null;
  if (quote.at - lastAt > GOLD_STRATEGY.maxGapMs)
    return {
      status: "unresolved",
      targetsHit: signal.targetsHit,
      reason: "data_gap",
      loss: 0.5,
    };
  const buy = signal.direction === "buy";
  if (buy ? quote.price <= signal.stop : quote.price >= signal.stop) {
    const ratio =
      Math.abs(quote.price - signal.entry) /
      Math.abs(signal.entry - signal.stop);
    return {
      status: "stopped",
      targetsHit: signal.targetsHit,
      reason: "observed_stop",
      loss: 0.5 * Math.max(1, ratio),
    };
  }
  let hit = signal.targetsHit;
  while (
    hit < signal.targets.length &&
    (buy
      ? quote.price >= signal.targets[hit]
      : quote.price <= signal.targets[hit])
  )
    hit++;
  if (hit === signal.targets.length)
    return {
      status: "target",
      targetsHit: hit,
      reason: "observed_target",
      loss: 0,
    };
  if (quote.at - signal.openedAt >= GOLD_STRATEGY.maxHoldMinutes * MINUTE)
    return {
      status: "unresolved",
      targetsHit: hit,
      reason: "time_limit",
      loss: 0.5,
    };
  return { status: "open", targetsHit: hit, reason: "observing", loss: 0 };
}

export function marketStatus(row, now = Date.now()) {
  const asOf = row?.last_quote_at ? Date.parse(row.last_quote_at) : null;
  const fresh =
    asOf !== null &&
    now - asOf <=
      (row?.priceSource === "mt5" ? 15000 : GOLD_STRATEGY.maxGapMs) &&
    asOf <= now + 5000;
  return {
    source: row?.priceSource === "mt5" ? "MT5:xauusd.s" : GOLD_SOURCE,
    sourceName:
      row?.priceSource === "mt5"
        ? "MT5 · xauusd.s · أسعار الوسيط"
        : "Gold API · سعر مرجعي للذهب بالدولار/أونصة",
    strategy:
      row?.priceSource === "mt5"
        ? "mt5-m15-8-21-m1-pullback-structure-v4"
        : GOLD_STRATEGY.id,
    enabled: Boolean(row?.enabled),
    fresh,
    price: fresh ? Number(row.last_price) : null,
    asOf,
    checkedAt: row?.last_attempt_at ? Date.parse(row.last_attempt_at) : null,
    reason: !fresh
      ? row?.priceSource === "mt5"
        ? "awaiting_mt5"
        : "awaiting_fresh_quote"
      : row?.reason || "warming_up",
    progressMinutes: Math.min(
      row?.progress_minutes || 0,
      row?.priceSource === "mt5" ? 315 : GOLD_STRATEGY.windowMinutes,
    ),
    requiredMinutes:
      row?.priceSource === "mt5" ? 315 : GOLD_STRATEGY.windowMinutes,
    minimumObservedMinutes:
      row?.priceSource === "mt5" ? 315 : GOLD_STRATEGY.minObservedMinutes,
    recentRequiredMinutes: GOLD_STRATEGY.recentMinutes,
    recentObservedMinutes: row?.analysis?.recent ?? 0,
    recentMaxGapSeconds: Math.ceil((row?.analysis?.recentMaxGapMs ?? 0) / 1000),
    trendBars: row?.analysis?.trendBars ?? 0,
    requiredTrendBars: GOLD_STRATEGY.slow,
    seedWindowMinutes: GOLD_STRATEGY.seedMinutes,
    cumulativeRiskLimitEnabled: false,
    samplingSeconds: row?.sampling_seconds === 3 ? 3 : 30,
    historicalReplayAvailable: false,
    notice:
      row?.priceSource === "mt5"
        ? "استراتيجية 30 أكتوبر المعدّلة (ارتداد EMA 21 بدون كسر 20 شمعة + هيكل 90 دقيقة RR>=1.2) من شموع MT5 المكتملة."
        : "استراتيجية 30 أكتوبر المعدّلة (ارتداد EMA 21 بدون كسر 20 شمعة + هيكل 90 دقيقة RR>=1.2) من القراءات المرجعية.",
  };
}
