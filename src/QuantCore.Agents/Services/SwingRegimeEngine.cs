using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;
using Npgsql;
using NpgsqlTypes;

namespace QuantCore.Agents.Services;

public sealed record OhlcvBar(long OpenTimeMs, decimal Open, decimal High, decimal Low, decimal Close, decimal Volume);

public sealed record H2EntryPlan(
    string Symbol,
    string Sleeve, // "TREND" or "M1B"
    decimal EntryRefPrice,
    decimal StopPrice,
    decimal? TpPrice,
    decimal StopDistancePct,
    long BarOpenMs,
    decimal Adx1d,
    decimal Z20Prev4h
);

public sealed record H2ExitDecision(
    bool ShouldExit,
    string ExitAction,
    bool UseMakerExit,
    string Reason
);

public sealed record H2PersistedPosition(
    string Symbol,
    string Sleeve,
    decimal EntryPrice,
    decimal Quantity,
    decimal StopPrice,
    decimal? TpPrice,
    decimal BestPrice,
    decimal EntryFeeUsdt,
    long EntryBarOpenMs,
    DateTimeOffset OpenedUtc
);

internal sealed record DailyIndicators(
    bool IsReady,
    long LastClosedBarMs,
    decimal Close,
    decimal Ema20,
    decimal Ema50,
    decimal Atr14,
    decimal Adx14,
    decimal HighPriorN,
    decimal LowPriorExit
);

internal sealed record FourHourIndicators(
    bool IsReady,
    long LastClosedBarMs,
    decimal Open,
    decimal Close,
    decimal Atr14,
    decimal Adx14,
    decimal Rsi14,
    decimal Sma20,
    decimal Z20Prev
);

/// <summary>
/// Deterministic H2 2-Regime Engine (3-year validated on BTC/ETH/SOL Spot):
///   - Sleeve A (TREND): 1D ADX >= 20, 1D close > 20d High, close > EMA50, EMA20 >= EMA50.
///     Exits via 2.5 ATR initial / 2.8 ATR trailing stop OR completed 1D close < 10d Low.
///   - Sleeve B (M1B):   1D ADX < 20 (strictly mutually exclusive), 4h Z20[prev] < -1.8,
///     4h green candle, RSI14 < 40, ADX14 < 38, ATR/C >= 0.4%.
///     Exits via 2.0 ATR taker SL, 0% maker TP at max(|SMA20-entry|, 1.4 ATR), or 72h time stop.
///   - Enforces BTC -> ETH -> SOL priority, single concentrated slot, 12h SL cooldown,
///     and PostgreSQL persistence across restarts.
/// </summary>
public sealed class SwingRegimeEngine
{
    private static readonly string[] PriorityOrder = { "BTCUSDT", "ETHUSDT", "SOLUSDT" };

    private static readonly HttpClient Http = new()
    {
        Timeout = TimeSpan.FromSeconds(8)
    };

    private static readonly string[] BinanceHosts =
    {
        "https://data-api.binance.vision",
        "https://api.binance.com"
    };

    private static readonly ConcurrentDictionary<string, decimal> PlannedStopDistPctBySymbol =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly IConfiguration? _config;
    private readonly ILogger? _logger;
    private readonly string? _pgConnStr;
    private int _schemaReady;

    private readonly ConcurrentDictionary<string, (DateTimeOffset FetchedUtc, List<OhlcvBar> Bars)> _cache1d =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, (DateTimeOffset FetchedUtc, List<OhlcvBar> Bars)> _cache4h =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly ConcurrentDictionary<string, H2EntryPlan> _pendingPlans =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, H2PersistedPosition> _activePositions =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _cooldowns =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, long> _lastEntryBarMs =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, DateTimeOffset> _lastTrailPersistUtc =
        new(StringComparer.OrdinalIgnoreCase);

    static SwingRegimeEngine()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd("quant-core-h2/3.0");
    }

    public SwingRegimeEngine() { }

    public SwingRegimeEngine(IConfiguration config, ILogger logger)
    {
        _config = config;
        _logger = logger;
        _pgConnStr = config.GetConnectionString("DefaultConnection")
            ?? config["POSTGRES_CONNECTION_STRING"]
            ?? config["POSTGRES_CONNECTION"];
    }

    private decimal AdxSwitch => _config?.GetValue<decimal>("H2_ADX_SWITCH", 20.0m) ?? 20.0m;
    private int DonchianEntryBars => _config?.GetValue<int>("H2_DONCHIAN_ENTRY_DAYS", 20) ?? 20;
    private int DonchianExitBars => _config?.GetValue<int>("H2_DONCHIAN_EXIT_DAYS", 10) ?? 10;
    private decimal TrendInitialSlAtr => _config?.GetValue<decimal>("H2_TREND_INITIAL_SL_ATR", 2.5m) ?? 2.5m;
    private decimal TrendTrailAtr => _config?.GetValue<decimal>("H2_TREND_TRAIL_ATR", 2.8m) ?? 2.8m;
    private decimal M1bZThreshold => _config?.GetValue<decimal>("H2_M1B_Z_THRESHOLD", 1.8m) ?? 1.8m;
    private decimal M1bMaxAdx4h => _config?.GetValue<decimal>("H2_M1B_MAX_ADX_4H", 38.0m) ?? 38.0m;
    private decimal M1bMaxRsi4h => _config?.GetValue<decimal>("H2_M1B_MAX_RSI_4H", 40.0m) ?? 40.0m;
    private decimal M1bSlAtr => _config?.GetValue<decimal>("H2_M1B_SL_ATR", 2.0m) ?? 2.0m;
    private decimal M1bMinTpAtr => _config?.GetValue<decimal>("H2_M1B_MIN_TP_ATR", 1.4m) ?? 1.4m;
    private double M1bMaxHoldHours => _config?.GetValue<double>("H2_M1B_MAX_HOLD_HOURS", 72.0) ?? 72.0;
    private double SlCooldownHours => _config?.GetValue<double>("H2_SL_COOLDOWN_HOURS", 12.0) ?? 12.0;

    public static decimal TryGetPlannedStopDistancePct(string symbol, decimal fallback = 0.06m)
    {
        if (PlannedStopDistPctBySymbol.TryGetValue(symbol.Trim().ToUpperInvariant(), out decimal dist) && dist > 0.001m)
        {
            return dist;
        }
        return fallback;
    }

    public async Task EnsureWarmAsync(string symbol, CancellationToken ct)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        await RefreshBarsIfStaleAsync(sym, "1d", 120, _cache1d, TimeSpan.FromMinutes(10), ct);
        await RefreshBarsIfStaleAsync(sym, "4h", 120, _cache4h, TimeSpan.FromMinutes(5), ct);
    }

    public async Task<H2PersistedPosition?> TryLoadPersistedPositionAsync(string symbol, CancellationToken ct)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        if (_activePositions.TryGetValue(sym, out var cached))
        {
            return cached;
        }
        if (string.IsNullOrWhiteSpace(_pgConnStr))
        {
            return null;
        }

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            await EnsureSchemaAsync(conn, ct);

            const string sql = @"
                SELECT symbol, sleeve, entry_price, quantity, stop_price, tp_price, best_price,
                       entry_fee_usdt, entry_bar_open_ms, opened_at
                FROM h2_position_state
                WHERE symbol = @Symbol;";
            await using var cmd = new NpgsqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("Symbol", sym);
            await using var reader = await cmd.ExecuteReaderAsync(ct);
            if (!await reader.ReadAsync(ct))
            {
                return null;
            }

            var pos = new H2PersistedPosition(
                reader.GetString(0),
                reader.GetString(1),
                reader.GetDecimal(2),
                reader.GetDecimal(3),
                reader.GetDecimal(4),
                reader.IsDBNull(5) ? null : reader.GetDecimal(5),
                reader.GetDecimal(6),
                reader.GetDecimal(7),
                reader.GetInt64(8),
                reader.GetFieldValue<DateTimeOffset>(9));

            _activePositions[sym] = pos;
            _logger?.LogInformation(
                "[H2-RESTORE] Resumed open {Sleeve} position on {Symbol} | Entry={Entry:F4} Stop={Stop:F4} TP={Tp} Best={Best:F4}",
                pos.Sleeve, pos.Symbol, pos.EntryPrice, pos.StopPrice, pos.TpPrice?.ToString("F4") ?? "TRAIL", pos.BestPrice);
            return pos;
        }
        catch (Exception ex)
        {
            _logger?.LogWarning(ex, "[H2-WARN] Failed to load persisted state for {Symbol}", sym);
            return null;
        }
    }

    public async Task<bool> PassesH2EntryAsync(
        string symbol,
        decimal currentPrice,
        IEnumerable<string> candidateSymbols,
        Queue<decimal> recentTicks,
        bool enableToxicityGuard,
        decimal toxicityDropBps,
        CancellationToken ct)
    {
        if (currentPrice <= 0m) return false;
        string sym = symbol.Trim().ToUpperInvariant();

        // Enforce single concentrated slot across all symbols
        if (await HasAnyActivePositionAsync(ct))
        {
            return false;
        }

        var ordered = BuildPriorityUniverse(candidateSymbols);
        foreach (string s in ordered)
        {
            await EnsureWarmAsync(s, ct);
        }

        // Priority A: 1D Trend Breakout across BTC -> ETH -> SOL (mutually exclusive: 1D ADX >= 20)
        H2EntryPlan? winner = null;
        foreach (string s in ordered)
        {
            if (await IsInCooldownAsync(s, ct)) continue;
            decimal px = string.Equals(s, sym, StringComparison.OrdinalIgnoreCase) ? currentPrice : GetLatestClose4h(s);
            var trendPlan = EvaluateTrendSignal(s, px);
            if (trendPlan is not null)
            {
                winner = trendPlan;
                break;
            }
        }

        // Priority B: 4h M1b Mean Reversion across BTC -> ETH -> SOL (mutually exclusive: 1D ADX < 20)
        if (winner is null)
        {
            foreach (string s in ordered)
            {
                if (await IsInCooldownAsync(s, ct)) continue;
                decimal px = string.Equals(s, sym, StringComparison.OrdinalIgnoreCase) ? currentPrice : GetLatestClose4h(s);
                var m1bPlan = EvaluateM1bSignal(s, px);
                if (m1bPlan is not null)
                {
                    winner = m1bPlan;
                    break;
                }
            }
        }

        if (winner is null || !string.Equals(winner.Symbol, sym, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        // Guard against firing multiple entries inside the exact same closed bar
        if (_lastEntryBarMs.TryGetValue(sym, out long prevBarMs) && prevBarMs == winner.BarOpenMs)
        {
            return false;
        }

        // Apply Binance lead-lag toxicity guard on passive M1B maker entries
        if (winner.Sleeve == "M1B" && enableToxicityGuard && !PassesBinanceToxicityGuard(recentTicks, toxicityDropBps))
        {
            return false;
        }

        _pendingPlans[sym] = winner;
        PlannedStopDistPctBySymbol[sym] = winner.StopDistancePct;

        _logger?.LogInformation(
            "[H2-SIGNAL] {Sleeve} BUY {Symbol} @ {Price:F4} | Stop={Stop:F4} ({StopPct:P2}) | TP={Tp} | 1D_ADX={Adx:F1} | 4h_Zprev={Z:F2}",
            winner.Sleeve, winner.Symbol, currentPrice, winner.StopPrice, winner.StopDistancePct,
            winner.TpPrice?.ToString("F4") ?? "TRAIL", winner.Adx1d, winner.Z20Prev4h);

        return true;
    }

    public async Task RecordOpenPositionAsync(
        string symbol,
        decimal actualEntryPrice,
        decimal quantity,
        decimal entryFeeUsdt,
        CancellationToken ct)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        if (!_pendingPlans.TryRemove(sym, out var plan))
        {
            var d = ComputeDailyIndicators(sym);
            decimal fallbackStop = actualEntryPrice * 0.94m;
            if (d.IsReady && d.Atr14 > 0m) fallbackStop = actualEntryPrice - TrendInitialSlAtr * d.Atr14;
            plan = new H2EntryPlan(sym, "M1B", actualEntryPrice, fallbackStop, actualEntryPrice * 1.04m, 0.06m, 0, d.Adx14, 0m);
        }

        // Anchor stop/TP relative to actual fill price preserving planned risk distance
        decimal stopPrice = plan.StopPrice;
        decimal? tpPrice = plan.TpPrice;
        if (plan.EntryRefPrice > 0m && actualEntryPrice > 0m)
        {
            decimal stopDelta = plan.EntryRefPrice - plan.StopPrice;
            if (stopDelta > 0m) stopPrice = actualEntryPrice - stopDelta;
            if (plan.TpPrice.HasValue)
            {
                decimal tpDelta = plan.TpPrice.Value - plan.EntryRefPrice;
                if (tpDelta > 0m) tpPrice = actualEntryPrice + tpDelta;
            }
        }

        var pos = new H2PersistedPosition(
            sym,
            plan.Sleeve,
            actualEntryPrice,
            quantity,
            stopPrice,
            tpPrice,
            actualEntryPrice,
            entryFeeUsdt,
            plan.BarOpenMs,
            DateTimeOffset.UtcNow);

        _activePositions[sym] = pos;
        if (plan.BarOpenMs > 0)
        {
            _lastEntryBarMs[sym] = plan.BarOpenMs;
        }

        if (string.IsNullOrWhiteSpace(_pgConnStr)) return;

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            await EnsureSchemaAsync(conn, ct);

            const string sql = @"
                INSERT INTO h2_position_state
                    (symbol, sleeve, entry_price, quantity, stop_price, tp_price, best_price, entry_fee_usdt, entry_bar_open_ms, opened_at, updated_at)
                VALUES
                    (@Symbol, @Sleeve, @EntryPrice, @Qty, @StopPrice, @TpPrice, @BestPrice, @EntryFee, @BarMs, @OpenedAt, NOW())
                ON CONFLICT (symbol) DO UPDATE SET
                    sleeve = EXCLUDED.sleeve,
                    entry_price = EXCLUDED.entry_price,
                    quantity = EXCLUDED.quantity,
                    stop_price = EXCLUDED.stop_price,
                    tp_price = EXCLUDED.tp_price,
                    best_price = EXCLUDED.best_price,
                    entry_fee_usdt = EXCLUDED.entry_fee_usdt,
                    entry_bar_open_ms = EXCLUDED.entry_bar_open_ms,
                    opened_at = EXCLUDED.opened_at,
                    updated_at = NOW();";
            await using var cmd = new NpgsqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("Symbol", pos.Symbol);
            cmd.Parameters.AddWithValue("Sleeve", pos.Sleeve);
            cmd.Parameters.AddWithValue("EntryPrice", pos.EntryPrice);
            cmd.Parameters.AddWithValue("Qty", pos.Quantity);
            cmd.Parameters.AddWithValue("StopPrice", pos.StopPrice);
            cmd.Parameters.AddWithValue("TpPrice", NpgsqlDbType.Numeric, (object?)pos.TpPrice ?? DBNull.Value);
            cmd.Parameters.AddWithValue("BestPrice", pos.BestPrice);
            cmd.Parameters.AddWithValue("EntryFee", pos.EntryFeeUsdt);
            cmd.Parameters.AddWithValue("BarMs", pos.EntryBarOpenMs);
            cmd.Parameters.AddWithValue("OpenedAt", pos.OpenedUtc);
            await cmd.ExecuteNonQueryAsync(ct);
        }
        catch (Exception ex)
        {
            _logger?.LogWarning(ex, "[H2-WARN] Failed to persist open position for {Symbol}", sym);
        }
    }

    public async Task<H2ExitDecision> EvaluateOpenPositionExitAsync(
        string symbol,
        decimal currentPrice,
        decimal fallbackEntryPrice,
        DateTimeOffset fallbackOpenedUtc,
        CancellationToken ct)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        await EnsureWarmAsync(sym, ct);

        if (!_activePositions.TryGetValue(sym, out var pos))
        {
            pos = await TryLoadPersistedPositionAsync(sym, ct);
        }

        if (pos is null)
        {
            // Defensive fallback if an orphaned position exists without h2_position_state
            decimal atrPct = GetHourlyAtrPct(sym, 0.015m, 0.06m);
            decimal slP = fallbackEntryPrice * (1m - 2.0m * atrPct);
            decimal tpP = fallbackEntryPrice * (1m + 2.0m * atrPct);
            if (currentPrice <= slP) return new H2ExitDecision(true, "SELL_STOP_LOSS", false, "Fallback SL");
            if (currentPrice >= tpP) return new H2ExitDecision(true, "SELL_TAKE_PROFIT", true, "Fallback TP");
            if ((DateTimeOffset.UtcNow - fallbackOpenedUtc).TotalHours >= M1bMaxHoldHours)
                return new H2ExitDecision(true, "SELL_TIME_STOP", currentPrice > fallbackEntryPrice, "Fallback 72h TimeStop");
            return new H2ExitDecision(false, string.Empty, false, "Hold");
        }

        if (pos.Sleeve == "M1B")
        {
            // Conservative tie-break: check stop-loss before take-profit
            if (currentPrice <= pos.StopPrice)
            {
                return new H2ExitDecision(true, "SELL_STOP_LOSS", false, $"M1B SL hit ({currentPrice:F4} <= {pos.StopPrice:F4})");
            }
            if (pos.TpPrice.HasValue && currentPrice >= pos.TpPrice.Value)
            {
                return new H2ExitDecision(true, "SELL_TAKE_PROFIT", true, $"M1B 0% Maker TP hit ({currentPrice:F4} >= {pos.TpPrice.Value:F4})");
            }
            if ((DateTimeOffset.UtcNow - pos.OpenedUtc).TotalHours >= M1bMaxHoldHours)
            {
                return new H2ExitDecision(true, "SELL_TIME_STOP", currentPrice > pos.EntryPrice, $"M1B {M1bMaxHoldHours:F0}h time stop");
            }
            return new H2ExitDecision(false, string.Empty, false, "M1B Hold");
        }

        // TREND sleeve: hard/trailing 1D ATR stop + completed 1D Donchian-10 exit
        if (currentPrice <= pos.StopPrice)
        {
            return new H2ExitDecision(true, "SELL_STOP_LOSS", false, $"TREND Trail SL hit ({currentPrice:F4} <= {pos.StopPrice:F4})");
        }

        var d = ComputeDailyIndicators(sym);
        if (currentPrice > pos.BestPrice)
        {
            decimal newStop = pos.StopPrice;
            if (d.IsReady && d.Atr14 > 0m)
            {
                newStop = Math.Max(pos.StopPrice, currentPrice - TrendTrailAtr * d.Atr14);
            }
            var updated = pos with { BestPrice = currentPrice, StopPrice = newStop };
            _activePositions[sym] = updated;
            await PersistTrailingStopThrottledAsync(updated, ct);
        }

        // Completed 1D Donchian-10 exit (only after the entry day has closed)
        if (d.IsReady && d.LastClosedBarMs > pos.EntryBarOpenMs && d.LowPriorExit > 0m && d.Close < d.LowPriorExit)
        {
            return new H2ExitDecision(true, "SELL_TIME_STOP", false, $"TREND 1D Donchian-{DonchianExitBars} exit ({d.Close:F4} < {d.LowPriorExit:F4})");
        }

        return new H2ExitDecision(false, string.Empty, false, "TREND Hold");
    }

    public async Task RecordClosedPositionAsync(string symbol, string exitAction, CancellationToken ct)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        _activePositions.TryRemove(sym, out var closedPos);
        _pendingPlans.TryRemove(sym, out _);
        PlannedStopDistPctBySymbol.TryRemove(sym, out _);

        bool applyCooldown = string.Equals(exitAction, "SELL_STOP_LOSS", StringComparison.OrdinalIgnoreCase);
        DateTimeOffset cooldownUntil = applyCooldown
            ? DateTimeOffset.UtcNow.AddHours(SlCooldownHours)
            : DateTimeOffset.UtcNow;

        if (applyCooldown)
        {
            _cooldowns[sym] = cooldownUntil;
        }

        if (string.IsNullOrWhiteSpace(_pgConnStr)) return;

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            await EnsureSchemaAsync(conn, ct);

            await using (var delCmd = new NpgsqlCommand("DELETE FROM h2_position_state WHERE symbol = @Symbol;", conn))
            {
                delCmd.Parameters.AddWithValue("Symbol", sym);
                await delCmd.ExecuteNonQueryAsync(ct);
            }

            if (applyCooldown)
            {
                const string cdSql = @"
                    INSERT INTO h2_symbol_cooldowns (symbol, cooldown_until, last_entry_bar_ms, updated_at)
                    VALUES (@Symbol, @Until, @BarMs, NOW())
                    ON CONFLICT (symbol) DO UPDATE SET
                        cooldown_until = EXCLUDED.cooldown_until,
                        last_entry_bar_ms = EXCLUDED.last_entry_bar_ms,
                        updated_at = NOW();";
                await using var cdCmd = new NpgsqlCommand(cdSql, conn);
                cdCmd.Parameters.AddWithValue("Symbol", sym);
                cdCmd.Parameters.AddWithValue("Until", cooldownUntil);
                cdCmd.Parameters.AddWithValue("BarMs", closedPos?.EntryBarOpenMs ?? 0L);
                await cdCmd.ExecuteNonQueryAsync(ct);
            }
        }
        catch (Exception ex)
        {
            _logger?.LogWarning(ex, "[H2-WARN] Failed to clear closed H2 position state for {Symbol}", sym);
        }
    }

    // Backward-compatible helpers kept intact for existing callers/tests
    public decimal GetHourlyAtrPct(string symbol, decimal minAtrPct, decimal maxAtrPct)
    {
        var h4 = ComputeFourHourIndicators(symbol.Trim().ToUpperInvariant());
        if (!h4.IsReady || h4.Close <= 0m) return minAtrPct;
        return Math.Clamp(h4.Atr14 / h4.Close, minAtrPct, maxAtrPct);
    }

    public bool PassesSwingEntry(string profileKey, string symbol, decimal currentPrice, decimal minAtrPct = 0.004m)
    {
        string sym = symbol.Trim().ToUpperInvariant();
        return EvaluateTrendSignal(sym, currentPrice) is not null || EvaluateM1bSignal(sym, currentPrice) is not null;
    }

    public static bool PassesBinanceToxicityGuard(Queue<decimal> recentTicks, decimal maxDropBps = 4.0m)
    {
        if (recentTicks.Count < 4) return true;
        decimal[] arr = recentTicks.ToArray();
        int n = arr.Length;
        decimal curr = arr[n - 1];
        decimal prev1 = arr[n - 2];
        decimal prev2 = arr[n - 3];

        if (curr < prev1 && prev1 < prev2) return false;

        int lookback = Math.Min(6, n);
        decimal localHigh = 0m;
        for (int i = n - lookback; i < n; i++)
        {
            if (arr[i] > localHigh) localHigh = arr[i];
        }
        if (localHigh <= 0m) return true;

        decimal dropBps = ((localHigh - curr) / localHigh) * 10_000m;
        return dropBps <= maxDropBps;
    }

    private H2EntryPlan? EvaluateTrendSignal(string sym, decimal currentPrice)
    {
        if (currentPrice <= 0m) return null;
        var d = ComputeDailyIndicators(sym);
        if (!d.IsReady || d.Atr14 <= 0m) return null;

        // Strictly mutually exclusive: TREND only when 1D ADX >= 20
        if (d.Adx14 < AdxSwitch) return null;

        bool breakout = d.Close > d.HighPriorN && d.Close > d.Ema50 && d.Ema20 >= d.Ema50;
        if (!breakout) return null;

        decimal stopP = currentPrice - TrendInitialSlAtr * d.Atr14;
        if (stopP <= 0m) return null;
        decimal stopDistPct = (currentPrice - stopP) / currentPrice;

        return new H2EntryPlan(sym, "TREND", currentPrice, stopP, null, stopDistPct, d.LastClosedBarMs, d.Adx14, 0m);
    }

    private H2EntryPlan? EvaluateM1bSignal(string sym, decimal currentPrice)
    {
        if (currentPrice <= 0m) return null;
        var d = ComputeDailyIndicators(sym);
        var h4 = ComputeFourHourIndicators(sym);
        if (!d.IsReady || !h4.IsReady || h4.Atr14 <= 0m || h4.Close <= 0m) return null;

        // Strictly mutually exclusive: M1B only when 1D ADX < 20
        if (d.Adx14 >= AdxSwitch) return null;

        if ((h4.Atr14 / h4.Close) < 0.004m || h4.Adx14 >= M1bMaxAdx4h) return null;

        bool signal = h4.Z20Prev < -M1bZThreshold && h4.Close > h4.Open && h4.Rsi14 < M1bMaxRsi4h;
        if (!signal) return null;

        decimal stopP = currentPrice - M1bSlAtr * h4.Atr14;
        if (stopP <= 0m) return null;
        decimal tpDist = Math.Max(Math.Abs(h4.Sma20 - currentPrice), M1bMinTpAtr * h4.Atr14);
        decimal tpP = currentPrice + tpDist;
        decimal stopDistPct = (currentPrice - stopP) / currentPrice;

        return new H2EntryPlan(sym, "M1B", currentPrice, stopP, tpP, stopDistPct, h4.LastClosedBarMs, d.Adx14, h4.Z20Prev);
    }

    private DailyIndicators ComputeDailyIndicators(string sym)
    {
        if (!_cache1d.TryGetValue(sym, out var entry) || entry.Bars.Count < 65)
            return new DailyIndicators(false, 0, 0, 0, 0, 0, 0, 0, 0);

        // Strictly completed 1D candles (exclude still-forming final candle)
        var bars = entry.Bars;
        int n = bars.Count - 1;
        if (n < 60) return new DailyIndicators(false, 0, 0, 0, 0, 0, 0, 0, 0);

        var (atr, adx, _, ema20, ema50, _, _) = ComputeCoreIndicators(bars, n);
        int last = n - 1;

        decimal hiN = 0m;
        for (int i = Math.Max(0, last - DonchianEntryBars); i < last; i++)
        {
            if (bars[i].High > hiN) hiN = bars[i].High;
        }

        decimal loEx = decimal.MaxValue;
        for (int i = Math.Max(0, last - DonchianExitBars); i < last; i++)
        {
            if (bars[i].Low < loEx) loEx = bars[i].Low;
        }
        if (loEx == decimal.MaxValue) loEx = 0m;

        return new DailyIndicators(true, bars[last].OpenTimeMs, bars[last].Close, ema20[last], ema50[last], atr[last], adx[last], hiN, loEx);
    }

    private FourHourIndicators ComputeFourHourIndicators(string sym)
    {
        if (!_cache4h.TryGetValue(sym, out var entry) || entry.Bars.Count < 40)
            return new FourHourIndicators(false, 0, 0, 0, 0, 0, 50, 0, 0);

        // Strictly completed 4h candles (exclude still-forming final candle)
        var bars = entry.Bars;
        int n = bars.Count - 1;
        if (n < 35) return new FourHourIndicators(false, 0, 0, 0, 0, 0, 50, 0, 0);

        var (atr, adx, rsi, _, _, sma20, z20) = ComputeCoreIndicators(bars, n);
        int last = n - 1;
        return new FourHourIndicators(true, bars[last].OpenTimeMs, bars[last].Open, bars[last].Close, atr[last], adx[last], rsi[last], sma20[last], z20[last - 1]);
    }

    private static (decimal[] Atr, decimal[] Adx, decimal[] Rsi, decimal[] Ema20, decimal[] Ema50, decimal[] Sma20, decimal[] Z20)
        ComputeCoreIndicators(List<OhlcvBar> bars, int n)
    {
        var h = new decimal[n];
        var l = new decimal[n];
        var c = new decimal[n];
        var tr = new decimal[n];
        var pdm = new decimal[n];
        var mdm = new decimal[n];

        for (int i = 0; i < n; i++)
        {
            h[i] = bars[i].High;
            l[i] = bars[i].Low;
            c[i] = bars[i].Close;
            if (i == 0)
            {
                tr[i] = h[i] - l[i];
            }
            else
            {
                tr[i] = Math.Max(h[i] - l[i], Math.Max(Math.Abs(h[i] - c[i - 1]), Math.Abs(l[i] - c[i - 1])));
                decimal up = h[i] - h[i - 1];
                decimal dn = l[i - 1] - l[i];
                pdm[i] = (up > dn && up > 0m) ? up : 0m;
                mdm[i] = (dn > up && dn > 0m) ? dn : 0m;
            }
        }

        decimal[] atr = Ema(tr, 14);
        decimal[] epdm = Ema(pdm, 14);
        decimal[] emdm = Ema(mdm, 14);

        var dx = new decimal[n];
        for (int i = 13; i < n; i++)
        {
            decimal denomA = Math.Max(atr[i], 0.0000000001m);
            decimal pdi = 100m * epdm[i] / denomA;
            decimal mdi = 100m * emdm[i] / denomA;
            dx[i] = 100m * Math.Abs(pdi - mdi) / Math.Max(pdi + mdi, 0.0000000001m);
        }
        decimal[] adx = Ema(dx, 14);

        var gains = new decimal[n];
        var losses = new decimal[n];
        for (int i = 1; i < n; i++)
        {
            decimal d = c[i] - c[i - 1];
            if (d > 0m) gains[i] = d;
            else losses[i] = -d;
        }
        decimal[] ag = Ema(gains, 14);
        decimal[] al = Ema(losses, 14);
        var rsi = new decimal[n];
        for (int i = 0; i < n; i++)
        {
            rsi[i] = 100m - 100m / (1m + ag[i] / Math.Max(al[i], 0.0000000001m));
        }

        decimal[] ema20 = Ema(c, 20);
        decimal[] ema50 = Ema(c, 50);

        var sma20 = new decimal[n];
        var z20 = new decimal[n];
        for (int i = 20; i < n; i++)
        {
            decimal sum = 0m;
            for (int k = i - 20; k < i; k++) sum += c[k];
            decimal mean = sum / 20m;
            decimal varSum = 0m;
            for (int k = i - 20; k < i; k++)
            {
                decimal diff = c[k] - mean;
                varSum += diff * diff;
            }
            decimal std = (decimal)Math.Sqrt((double)(varSum / 20m));
            sma20[i] = mean;
            z20[i] = std > 0.0000000001m ? (c[i] - mean) / std : 0m;
        }

        return (atr, adx, rsi, ema20, ema50, sma20, z20);
    }

    private decimal GetLatestClose4h(string sym)
    {
        if (_cache4h.TryGetValue(sym, out var entry) && entry.Bars.Count >= 2)
        {
            return entry.Bars[^1].Close;
        }
        return 0m;
    }

    private static List<string> BuildPriorityUniverse(IEnumerable<string> candidateSymbols)
    {
        var set = new HashSet<string>(
            candidateSymbols.Select(s => s.Trim().ToUpperInvariant()),
            StringComparer.OrdinalIgnoreCase);

        var ordered = new List<string>(PriorityOrder.Length);
        foreach (string p in PriorityOrder)
        {
            if (set.Count == 0 || set.Contains(p)) ordered.Add(p);
        }
        foreach (string extra in set)
        {
            if (!ordered.Contains(extra, StringComparer.OrdinalIgnoreCase)) ordered.Add(extra);
        }
        return ordered;
    }

    private async Task<bool> HasAnyActivePositionAsync(CancellationToken ct)
    {
        if (!_activePositions.IsEmpty) return true;
        if (string.IsNullOrWhiteSpace(_pgConnStr)) return false;

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            await EnsureSchemaAsync(conn, ct);
            await using var cmd = new NpgsqlCommand("SELECT COUNT(*) FROM h2_position_state;", conn);
            long cnt = Convert.ToInt64(await cmd.ExecuteScalarAsync(ct));
            return cnt > 0;
        }
        catch
        {
            return false;
        }
    }

    private async Task<bool> IsInCooldownAsync(string sym, CancellationToken ct)
    {
        if (_cooldowns.TryGetValue(sym, out var until) && DateTimeOffset.UtcNow < until)
        {
            return true;
        }
        if (string.IsNullOrWhiteSpace(_pgConnStr)) return false;

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            await EnsureSchemaAsync(conn, ct);
            const string sql = "SELECT cooldown_until, last_entry_bar_ms FROM h2_symbol_cooldowns WHERE symbol = @Symbol;";
            await using var cmd = new NpgsqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("Symbol", sym);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            if (await r.ReadAsync(ct))
            {
                var dbUntil = r.GetFieldValue<DateTimeOffset>(0);
                long dbBarMs = r.GetInt64(1);
                _cooldowns[sym] = dbUntil;
                if (dbBarMs > 0) _lastEntryBarMs[sym] = dbBarMs;
                return DateTimeOffset.UtcNow < dbUntil;
            }
        }
        catch
        {
            // Fall back to in-memory cooldown state
        }
        return false;
    }

    private async Task PersistTrailingStopThrottledAsync(H2PersistedPosition pos, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(_pgConnStr)) return;
        if (_lastTrailPersistUtc.TryGetValue(pos.Symbol, out var last) && (DateTimeOffset.UtcNow - last) < TimeSpan.FromSeconds(30))
        {
            return;
        }
        _lastTrailPersistUtc[pos.Symbol] = DateTimeOffset.UtcNow;

        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            const string sql = "UPDATE h2_position_state SET stop_price = @StopPrice, best_price = @BestPrice, updated_at = NOW() WHERE symbol = @Symbol;";
            await using var cmd = new NpgsqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("StopPrice", pos.StopPrice);
            cmd.Parameters.AddWithValue("BestPrice", pos.BestPrice);
            cmd.Parameters.AddWithValue("Symbol", pos.Symbol);
            await cmd.ExecuteNonQueryAsync(ct);
        }
        catch (Exception ex)
        {
            _logger?.LogWarning(ex, "[H2-WARN] Failed to persist trailing stop update for {Symbol}", pos.Symbol);
        }
    }

    private async Task EnsureSchemaAsync(NpgsqlConnection conn, CancellationToken ct)
    {
        if (Volatile.Read(ref _schemaReady) == 1) return;
        const string ddl = @"
            CREATE TABLE IF NOT EXISTS h2_position_state (
                symbol TEXT PRIMARY KEY,
                sleeve TEXT NOT NULL,
                entry_price NUMERIC(24,10) NOT NULL,
                quantity NUMERIC(24,10) NOT NULL,
                stop_price NUMERIC(24,10) NOT NULL,
                tp_price NUMERIC(24,10),
                best_price NUMERIC(24,10) NOT NULL,
                entry_fee_usdt NUMERIC(18,8) NOT NULL DEFAULT 0,
                entry_bar_open_ms BIGINT NOT NULL DEFAULT 0,
                opened_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
                updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
            );
            CREATE TABLE IF NOT EXISTS h2_symbol_cooldowns (
                symbol TEXT PRIMARY KEY,
                cooldown_until TIMESTAMPTZ NOT NULL,
                last_entry_bar_ms BIGINT NOT NULL DEFAULT 0,
                updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
            );";
        await using var cmd = new NpgsqlCommand(ddl, conn);
        await cmd.ExecuteNonQueryAsync(ct);
        Interlocked.Exchange(ref _schemaReady, 1);
    }

    private static async Task RefreshBarsIfStaleAsync(
        string sym,
        string interval,
        int limit,
        ConcurrentDictionary<string, (DateTimeOffset FetchedUtc, List<OhlcvBar> Bars)> cache,
        TimeSpan ttl,
        CancellationToken ct)
    {
        if (cache.TryGetValue(sym, out var existing) &&
            existing.Bars.Count >= 65 &&
            (DateTimeOffset.UtcNow - existing.FetchedUtc) < ttl)
        {
            return;
        }

        foreach (string host in BinanceHosts)
        {
            try
            {
                string url = $"{host}/api/v3/klines?symbol={sym}&interval={interval}&limit={limit}";
                using var resp = await Http.GetAsync(url, ct);
                if (!resp.IsSuccessStatusCode) continue;

                string json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.ValueKind != JsonValueKind.Array) continue;

                var bars = new List<OhlcvBar>(limit);
                foreach (var item in doc.RootElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Array || item.GetArrayLength() < 6) continue;
                    long openMs = item[0].GetInt64();
                    decimal o = ParseDec(item[1]);
                    decimal h = ParseDec(item[2]);
                    decimal l = ParseDec(item[3]);
                    decimal c = ParseDec(item[4]);
                    decimal v = ParseDec(item[5]);
                    if (c > 0m) bars.Add(new OhlcvBar(openMs, o, h, l, c, v));
                }

                if (bars.Count >= 65)
                {
                    cache[sym] = (DateTimeOffset.UtcNow, bars);
                    return;
                }
            }
            catch
            {
                // Try fallback host
            }
        }
    }

    private static decimal[] Ema(decimal[] values, int period)
    {
        var result = new decimal[values.Length];
        if (values.Length < period) return result;

        decimal sum = 0m;
        for (int i = 0; i < period; i++) sum += values[i];
        decimal ema = sum / period;
        result[period - 1] = ema;

        decimal alpha = 2m / (period + 1m);
        for (int i = period; i < values.Length; i++)
        {
            ema = alpha * values[i] + (1m - alpha) * ema;
            result[i] = ema;
        }
        return result;
    }

    private static decimal ParseDec(JsonElement el)
    {
        if (el.ValueKind == JsonValueKind.Number && el.TryGetDecimal(out decimal d)) return d;
        if (el.ValueKind == JsonValueKind.String &&
            decimal.TryParse(el.GetString(), NumberStyles.Any, CultureInfo.InvariantCulture, out decimal s))
            return s;
        return 0m;
    }
}
