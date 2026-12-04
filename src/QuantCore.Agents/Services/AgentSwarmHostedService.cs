using QuantCore.Agents.Execution;
using System.Collections.Concurrent;
using System.Text.Json;
using QuantCore.Agents.Client;
using QuantCore.Agents.Settlement;
using QuantCore.Contracts.Domain;

namespace QuantCore.Agents.Services;

public sealed record ParsedStrategyParams(
    decimal EntryThreshold,
    decimal StopLossAtr,
    decimal TakeProfitRr,
    decimal MaxSliceClaimPct,
    bool IsPromotedLive = false,
    decimal ModelConfidence = 0m,
    decimal ExpectedEdgeBps = 0m
);

public sealed record CarriedPositionState(
    string Symbol,
    decimal Quantity,
    decimal EntryPrice
);

public sealed class AgentSwarmHostedService : BackgroundService
{
    private const decimal TakerFeeRate = 0.0009m;
    private const decimal MakerFeeRate = 0.0000m;
    private const decimal BaseAtrPct = 0.0080m; // 80 bps baseline volatility unit

    private static readonly string[] AllProfiles =
    {
        "AGGRESSIVE_BREAKOUT",
        "BALANCED_SWING",
        "CAREFUL_MEAN_REVERSION"
    };

    private readonly IQuantApiClient _apiClient;
    private readonly IPositionSettlementStrategy _settlementStrategy;
    private readonly IEpisodeCommandWatcher _commandWatcher;
    private readonly IConfiguration _config;
    private readonly ILogger<AgentSwarmHostedService> _logger;
    private readonly IOrderExecutionGateway _executionGateway;

    // Tracks carried open positions across generations per (ProfileKey, Symbol) so agents
    // do not pay repeated 10 bps entry taker fees when continuing an existing trend slice.
    private readonly ConcurrentDictionary<string, CarriedPositionState> _carriedPositions = new();
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, (decimal OriginalEntryPrice, decimal LastMarkPrice, DateTimeOffset EntryUtc, decimal EntryFeeUsdt)> _carriedPriceState = new();
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, Queue<decimal>> _sharedPriceWindows = new(StringComparer.OrdinalIgnoreCase);
    private readonly SwingRegimeEngine _swingEngine;

    public AgentSwarmHostedService(
        IQuantApiClient apiClient,
        IPositionSettlementStrategy settlementStrategy,
        IEpisodeCommandWatcher commandWatcher,
        IConfiguration config,
        ILogger<AgentSwarmHostedService> logger,
        IOrderExecutionGateway? executionGateway = null)
    {
        _apiClient = apiClient;
        _settlementStrategy = settlementStrategy;
        _commandWatcher = commandWatcher;
        _config = config;
        _logger = logger;
        _executionGateway = executionGateway ?? new SimulatedExecutionGateway();
        _swingEngine = new SwingRegimeEngine(config, logger);
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        string configuredProfile = (_config["AGENT_PROFILE_KEY"] ?? "ALL").Trim().ToUpperInvariant();
        string[] targetProfiles = configuredProfile == "ALL"
            ? AllProfiles
            : configuredProfile.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        if (targetProfiles.Length == 0)
        {
            targetProfiles = AllProfiles;
        }

        int maxTicksPerEpisode = _config.GetValue<int>("EPISODE_MAX_TICKS", 40);
        int maxEpisodeSeconds = _config.GetValue<int>("EPISODE_MAX_SECONDS", 300);
        Guid agentId = Guid.NewGuid();
        int profileCursor = Random.Shared.Next(targetProfiles.Length);

        _logger.LogInformation(
            "[Agent {AgentId}] Started swarm worker | Profiles=[{Profiles}] | Mode={Mode} | MaxTicks={Ticks}",
            agentId, string.Join(",", targetProfiles), _settlementStrategy.StrategyName, maxTicksPerEpisode);

        while (!stoppingToken.IsCancellationRequested)
        {
            PoolSlotDto? slot = null;

            // Round-robin across configured profiles so all strategy pools evolve concurrently
            for (int attempt = 0; attempt < targetProfiles.Length; attempt++)
            {
                string candidateProfile = targetProfiles[(profileCursor + attempt) % targetProfiles.Length];
                slot = await _apiClient.CheckoutStrategySlotAsync(agentId, candidateProfile, stoppingToken);
                if (slot is not null)
                {
                    profileCursor = (profileCursor + attempt + 1) % targetProfiles.Length;
                    break;
                }
            }

            if (slot is null)
            {
                await Task.Delay(TimeSpan.FromSeconds(2), stoppingToken);
                continue;
            }

            await RunSingleEpisodeAsync(agentId, slot, maxTicksPerEpisode, maxEpisodeSeconds, stoppingToken);
        }
    }

    public async Task<EpisodeCommitResponse?> RunSingleEpisodeAsync(
        Guid agentId,
        PoolSlotDto slot,
        int maxTicks,
        int maxSeconds,
        CancellationToken stoppingToken)
    {
        var candidateSymbols = JsonSerializer.Deserialize<List<string>>(slot.CandidateSymbolsJson)
            ?? new List<string> { "SOLUSDT" };
        var strat = ParseStrategyPayload(slot.StrategyPayloadJson);

        bool isCarryMode = _settlementStrategy.StrategyName.Equals("CARRY_POSITIONS", StringComparison.OrdinalIgnoreCase);

        bool allowSyntheticTrading = _config.GetValue<bool>("ALLOW_SYNTHETIC_TRADING", false);
        bool enableSignalEntryGate = _config.GetValue<bool>("ENABLE_SIGNAL_ENTRY_GATE", false);
        bool useDynamicIntradayAtr = _config.GetValue<bool>("USE_DYNAMIC_INTRADAY_ATR", false);
        decimal minIntradayAtrPct = _config.GetValue<decimal>("MIN_INTRADAY_ATR_PCT", 0.0015m);
        decimal maxIntradayAtrPct = _config.GetValue<decimal>("MAX_INTRADAY_ATR_PCT", 0.0045m);
        decimal minEntryRangeBps = _config.GetValue<decimal>("MIN_ENTRY_RANGE_BPS", 15.0m);
        decimal minTakeProfitRr = _config.GetValue<decimal>("MIN_TAKE_PROFIT_RR", 1.20m);
        decimal maxTakeProfitRr = _config.GetValue<decimal>("MAX_TAKE_PROFIT_RR", 2.20m);
        bool enableSwingMode = _config.GetValue<bool>("ENABLE_SWING_MODE", false);
        bool enableToxicityGuard = _config.GetValue<bool>("ENABLE_TOXICITY_GUARD", false);
        decimal toxicityDropBps = _config.GetValue<decimal>("TOXICITY_DROP_BPS", 4.0m);
        double maxHoldHours = _config.GetValue<double>("MAX_HOLD_HOURS", 24.0);

        if (enableSwingMode)
        {
            foreach (var cSym in candidateSymbols)
            {
                await _swingEngine.EnsureWarmAsync(cSym, stoppingToken);
                string carryKey = $"{slot.ProfileKey}:{slot.ReplicaIndex}:{cSym}";
                if (!_carriedPositions.ContainsKey(carryKey))
                {
                    var restored = await _swingEngine.TryLoadPersistedPositionAsync(cSym, stoppingToken);
                    if (restored is not null && restored.Quantity > 0m)
                    {
                        _carriedPositions[carryKey] = new CarriedPositionState(cSym, restored.Quantity, restored.EntryPrice);
                        _carriedPriceState[carryKey] = (restored.EntryPrice, restored.EntryPrice, restored.OpenedUtc, restored.EntryFeeUsdt);
                    }
                }
            }
        }

        var openQuantities = new Dictionary<string, decimal>();
        var originalEntryPrices = new Dictionary<string, decimal>();
        var episodeMarkPrices = new Dictionary<string, decimal>();
        var entryTimestamps = new Dictionary<string, DateTimeOffset>();
        var entryFeesPaid = new Dictionary<string, decimal>();
        var latestPrices = new Dictionary<string, decimal>();
        var moves = new List<ExecutedMoveRecord>();

        using var durationCts = new CancellationTokenSource(TimeSpan.FromSeconds(maxSeconds));
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(
            stoppingToken,
            durationCts.Token,
            _commandWatcher.CurrentEpisodeResetToken);

        int ticksProcessed = 0;
        decimal realizedPnlUsdt = 0m;
        decimal initialNotionalUsdt = 0m;
        decimal peakEquityUsdt = 0m;
        decimal prevEquityUsdt = 0m;
        decimal maxDrawdownPct = 0m;

        // Welford online variance accumulators for tick-by-tick returns
        int returnCount = 0;
        double meanReturn = 0.0;
        double m2Return = 0.0;

        try
        {
            while (ticksProcessed < maxTicks && !linkedCts.Token.IsCancellationRequested)
            {
                var tick = await _commandWatcher.MarketTicksReader.ReadAsync(linkedCts.Token);
                if (tick.Price <= 0m) continue;

                bool isSyntheticTick = string.Equals(tick.Action, "SYNTHETIC_GBM", StringComparison.OrdinalIgnoreCase);
                if (isSyntheticTick && !allowSyntheticTrading)
                {
                    continue;
                }

                latestPrices[tick.Symbol] = tick.Price;
                var sharedWin = _sharedPriceWindows.GetOrAdd(tick.Symbol, _ => new Queue<decimal>(181));
                Queue<decimal> winSnapshot;
                lock (sharedWin)
                {
                    sharedWin.Enqueue(tick.Price);
                    if (sharedWin.Count > 180) sharedWin.Dequeue();
                    winSnapshot = new Queue<decimal>(sharedWin.ToArray());
                }

                ticksProcessed++;

                // 1. Unconditional Carried Position Adoption (per Profile + Replica) BEFORE Entry Signal Gate
                if (openQuantities.Count == 0 && originalEntryPrices.Count == 0 && candidateSymbols.Contains(tick.Symbol))
                {
                    string carryPrefix = $"{slot.ProfileKey}:{slot.ReplicaIndex}:";
                    string? pendingCarryKey = isCarryMode
                        ? _carriedPositions.Keys.FirstOrDefault(k => k.StartsWith(carryPrefix, StringComparison.OrdinalIgnoreCase))
                        : null;

                    if (pendingCarryKey is not null)
                    {
                        string pendingSym = pendingCarryKey.Substring(carryPrefix.Length);
                        if (!string.Equals(tick.Symbol, pendingSym, StringComparison.OrdinalIgnoreCase))
                        {
                            continue; // Wait for the carried symbol's tick instead of opening a second symbol
                        }

                        if (_carriedPositions.TryRemove(pendingCarryKey, out var carried) && carried.Quantity > 0m)
                        {
                            _carriedPriceState.TryRemove(pendingCarryKey, out var priceState);
                            decimal markBasis = priceState.LastMarkPrice > 0m ? priceState.LastMarkPrice : tick.Price;
                            decimal origBasis = priceState.OriginalEntryPrice > 0m ? priceState.OriginalEntryPrice : markBasis;
                            DateTimeOffset origEntryUtc = priceState.EntryUtc == default ? DateTimeOffset.UtcNow : priceState.EntryUtc;
                            decimal prevEntryFee = priceState.EntryFeeUsdt;

                            var claim = await _apiClient.ClaimSymbolSliceAsync(
                                new ShareSliceClaimRequest(
                                    agentId,
                                    slot.PoolInstanceId,
                                    tick.Symbol,
                                    strat.MaxSliceClaimPct,
                                    "LONG_ACCUMULATING"),
                                linkedCts.Token);

                            decimal activeQty = (claim is { Claimed: true, ReservedQuantity: > 0m })
                                ? claim.ReservedQuantity
                                : carried.Quantity;

                            decimal incrementalQty = Math.Max(0m, activeQty - carried.Quantity);
                            decimal deltaFee = Math.Round(incrementalQty * tick.Price * MakerFeeRate, 8);

                            // Blend original entry basis if quantity increased, preserve true basis otherwise
                            decimal blendedOrigBasis = incrementalQty > 0m && activeQty > 0m
                                ? ((carried.Quantity * origBasis) + (incrementalQty * tick.Price)) / activeQty
                                : origBasis;

                            openQuantities[tick.Symbol] = activeQty;
                            originalEntryPrices[tick.Symbol] = blendedOrigBasis;
                            episodeMarkPrices[tick.Symbol] = markBasis;
                            entryTimestamps[tick.Symbol] = origEntryUtc;
                            entryFeesPaid[tick.Symbol] = prevEntryFee + deltaFee;
                            if (!enableSwingMode) realizedPnlUsdt -= deltaFee;

                            initialNotionalUsdt = activeQty * markBasis;
                            peakEquityUsdt = initialNotionalUsdt + (activeQty * (tick.Price - markBasis)) - deltaFee;
                            prevEquityUsdt = peakEquityUsdt;

                            if (incrementalQty > 0m)
                            {
                                var orderRes = await _executionGateway.SubmitOrderAsync(
                                    new ExecutionOrderRequest(Guid.NewGuid(), tick.Symbol, "buy", incrementalQty, tick.Price, strat.IsPromotedLive, slot.ReplicaIndex, strat.ModelConfidence, strat.ExpectedEdgeBps, "ENTRY", slot.ProfileKey, isSyntheticTick),
                                    linkedCts.Token);
                                if (!orderRes.Accepted)
                                {
                                    _logger.LogWarning("[Agent {AgentId}] Carry delta order rejected ({Provider}/{Mode}): {Msg}",
                                        agentId, orderRes.Provider, orderRes.Mode, orderRes.Message);
                                }
                            }

                            moves.Add(new ExecutedMoveRecord(
                                tick.Symbol,
                                "CARRY_INHERIT_SLICE",
                                activeQty,
                                tick.Price,
                                deltaFee,
                                tick.TimestampMs));
                            // Fall through to section 2 so SL/TP is checked immediately on the adopted tick
                        }
                    }
                    else
                    {
                        if (enableSwingMode)
                        {
                            if (!await _swingEngine.PassesH2EntryAsync(
                                    tick.Symbol,
                                    tick.Price,
                                    candidateSymbols,
                                    winSnapshot,
                                    enableToxicityGuard,
                                    toxicityDropBps,
                                    linkedCts.Token))
                            {
                                continue;
                            }
                        }
                        else
                        {
                            if (enableSignalEntryGate && !PassesEntrySignalGate(slot.ProfileKey, strat.EntryThreshold, winSnapshot, minEntryRangeBps))
                            {
                                continue;
                            }
                            if (enableToxicityGuard && !SwingRegimeEngine.PassesBinanceToxicityGuard(winSnapshot, toxicityDropBps))
                            {
                                continue;
                            }
                        }

                        var claim = await _apiClient.ClaimSymbolSliceAsync(
                            new ShareSliceClaimRequest(
                                agentId,
                                slot.PoolInstanceId,
                                tick.Symbol,
                                strat.MaxSliceClaimPct,
                                "LONG_ACCUMULATING"),
                            linkedCts.Token);

                        if (claim is { Claimed: true, ReservedQuantity: > 0m })
                        {
                            decimal entryFee = Math.Round(claim.ReservedQuantity * tick.Price * MakerFeeRate, 8);
                            openQuantities[tick.Symbol] = claim.ReservedQuantity;
                            originalEntryPrices[tick.Symbol] = tick.Price;
                            episodeMarkPrices[tick.Symbol] = tick.Price;
                            entryTimestamps[tick.Symbol] = DateTimeOffset.UtcNow;
                            entryFeesPaid[tick.Symbol] = entryFee;
                            if (enableSwingMode)
                            {
                                await _swingEngine.RecordOpenPositionAsync(tick.Symbol, tick.Price, claim.ReservedQuantity, entryFee, linkedCts.Token);
                            }
                            else
                            {
                                realizedPnlUsdt -= entryFee;
                            }

                            initialNotionalUsdt = claim.ReservedQuantity * tick.Price;
                            peakEquityUsdt = initialNotionalUsdt - entryFee;
                            prevEquityUsdt = peakEquityUsdt;

                            var orderRes = await _executionGateway.SubmitOrderAsync(
                                new ExecutionOrderRequest(Guid.NewGuid(), tick.Symbol, "buy", claim.ReservedQuantity, tick.Price, strat.IsPromotedLive, slot.ReplicaIndex, strat.ModelConfidence, strat.ExpectedEdgeBps, "ENTRY", slot.ProfileKey, isSyntheticTick),
                                linkedCts.Token);
                            if (!orderRes.Accepted)
                            {
                                _logger.LogWarning("[Agent {AgentId}] Entry order rejected ({Provider}/{Mode}): {Msg}",
                                    agentId, orderRes.Provider, orderRes.Mode, orderRes.Message);
                            }

                            moves.Add(new ExecutedMoveRecord(
                                tick.Symbol,
                                "BUY_SLICE_CLAIM",
                                claim.ReservedQuantity,
                                tick.Price,
                                entryFee,
                                tick.TimestampMs));
                        }
                        continue;
                    }
                }

                // 2. Mark-to-Market Valuation, True-Basis Stop-Loss / Take-Profit & Online Sharpe Update
                if (openQuantities.TryGetValue(tick.Symbol, out decimal heldQty) && heldQty > 0m)
                {
                    decimal origEntryPrice = originalEntryPrices[tick.Symbol];
                    decimal markEntryPrice = episodeMarkPrices[tick.Symbol];
                    decimal priceReturnPct = (tick.Price - origEntryPrice) / origEntryPrice;

                    H2ExitDecision? h2Exit = enableSwingMode
                        ? await _swingEngine.EvaluateOpenPositionExitAsync(
                            tick.Symbol,
                            tick.Price,
                            origEntryPrice,
                            entryTimestamps.TryGetValue(tick.Symbol, out var h2OpenUtc) ? h2OpenUtc : DateTimeOffset.UtcNow,
                            linkedCts.Token)
                        : null;
                    decimal effectiveAtrPct = enableSwingMode
                        ? _swingEngine.GetHourlyAtrPct(tick.Symbol, minIntradayAtrPct, maxIntradayAtrPct)
                        : (useDynamicIntradayAtr
                            ? ComputeIntradayAtrPct(winSnapshot, minIntradayAtrPct, maxIntradayAtrPct)
                            : BaseAtrPct);
                    decimal effectiveSlAtr = enableSwingMode ? Math.Clamp(strat.StopLossAtr, 1.25m, 1.85m) : strat.StopLossAtr;
                    decimal effectiveTpRr = Math.Clamp(strat.TakeProfitRr, minTakeProfitRr, maxTakeProfitRr);
                    decimal stopLossPct = -effectiveSlAtr * effectiveAtrPct;
                    decimal takeProfitPct = effectiveSlAtr * effectiveAtrPct * effectiveTpRr;

                    decimal currentPositionValue = heldQty * tick.Price;
                    decimal currentEquity = initialNotionalUsdt + realizedPnlUsdt + (heldQty * (tick.Price - markEntryPrice));

                    if (prevEquityUsdt > 0m)
                    {
                        double stepRet = (double)((currentEquity - prevEquityUsdt) / prevEquityUsdt);
                        returnCount++;
                        double delta = stepRet - meanReturn;
                        meanReturn += delta / returnCount;
                        double delta2 = stepRet - meanReturn;
                        m2Return += delta * delta2;
                    }
                    prevEquityUsdt = currentEquity;

                    if (currentEquity > peakEquityUsdt)
                    {
                        peakEquityUsdt = currentEquity;
                    }
                    else if (peakEquityUsdt > 0m)
                    {
                        decimal dd = (peakEquityUsdt - currentEquity) / peakEquityUsdt;
                        if (dd > maxDrawdownPct) maxDrawdownPct = Math.Round(dd, 4);
                    }

                    bool h2ShouldExit = enableSwingMode && h2Exit is not null && h2Exit.ShouldExit;

                    // H2 Regime Exit (TREND trailing/Donchian-10 OR M1B SL/0%-Maker-TP/72h-TimeStop) or legacy ATR exit
                    if (h2ShouldExit || (!enableSwingMode && (priceReturnPct <= stopLossPct || priceReturnPct >= takeProfitPct)))
                    {
                        string exitAction = h2ShouldExit
                            ? h2Exit!.ExitAction
                            : (priceReturnPct >= takeProfitPct ? "SELL_TAKE_PROFIT" : "SELL_STOP_LOSS");
                        bool useMakerExit = h2ShouldExit
                            ? h2Exit!.UseMakerExit
                            : (exitAction == "SELL_TAKE_PROFIT");
                        decimal exitFee = Math.Round(currentPositionValue * (useMakerExit ? MakerFeeRate : TakerFeeRate), 8);

                        if (enableSwingMode)
                        {
                            decimal totalEntryFee = entryFeesPaid.GetValueOrDefault(tick.Symbol, 0m);
                            realizedPnlUsdt += heldQty * (tick.Price - origEntryPrice) - totalEntryFee - exitFee;
                            await _swingEngine.RecordClosedPositionAsync(tick.Symbol, exitAction, linkedCts.Token);
                        }
                        else
                        {
                            decimal episodeDeltaPnl = heldQty * (tick.Price - markEntryPrice);
                            realizedPnlUsdt += episodeDeltaPnl - exitFee;
                        }

                        openQuantities[tick.Symbol] = 0m;
                        _carriedPriceState.TryRemove($"{slot.ProfileKey}:{slot.ReplicaIndex}:{tick.Symbol}", out _);

                        var sellRes = await _executionGateway.SubmitOrderAsync(
                            new ExecutionOrderRequest(Guid.NewGuid(), tick.Symbol, "sell", heldQty, tick.Price, strat.IsPromotedLive, slot.ReplicaIndex, strat.ModelConfidence, strat.ExpectedEdgeBps, useMakerExit ? "TAKE_PROFIT" : "STOP_LOSS", slot.ProfileKey, isSyntheticTick),
                            linkedCts.Token);
                        if (!sellRes.Accepted)
                        {
                            _logger.LogWarning("[Agent {AgentId}] Exit order rejected ({Provider}/{Mode}): {Msg}",
                                agentId, sellRes.Provider, sellRes.Mode, sellRes.Message);
                        }

                        moves.Add(new ExecutedMoveRecord(
                            tick.Symbol,
                            exitAction,
                            heldQty,
                            tick.Price,
                            exitFee,
                            tick.TimestampMs));
                        break; // Position closed; settle episode immediately
                    }
                }
            }
        }
        catch (OperationCanceledException) when (!stoppingToken.IsCancellationRequested)
        {
            _logger.LogInformation("[Agent {AgentId}] Episode interrupted by Precedence Reset or Time Window.", agentId);
        }

        // Evaluate open positions at episode boundary (exact telescoping delta; preserve true original entry price)
        foreach (var (sym, qty) in openQuantities)
        {
            if (qty > 0m &&
                latestPrices.TryGetValue(sym, out decimal lastP) &&
                episodeMarkPrices.TryGetValue(sym, out decimal markP) &&
                originalEntryPrices.TryGetValue(sym, out decimal origP))
            {
                if (!enableSwingMode)
                {
                    realizedPnlUsdt += qty * (lastP - markP);
                }

                if (isCarryMode)
                {
                    string carryKey = $"{slot.ProfileKey}:{slot.ReplicaIndex}:{sym}";
                    var openUtc = entryTimestamps.TryGetValue(sym, out var tsVal) ? tsVal : DateTimeOffset.UtcNow;
                    var feePaid = entryFeesPaid.GetValueOrDefault(sym, 0m);
                    _carriedPositions[carryKey] = new CarriedPositionState(sym, qty, lastP);
                    _carriedPriceState[carryKey] = (origP, lastP, openUtc, feePaid);
                }
            }
        }

        decimal sharpeEstimate = ComputeAnnualizedSharpe(returnCount, meanReturn, m2Return);

        var context = new ActiveAgentContext(
            RunId: Guid.NewGuid(),
            PoolInstanceId: slot.PoolInstanceId,
            AgentId: agentId,
            ActorType: "AGENT",
            ProfileKey: slot.ProfileKey,
            ReplicaIndex: slot.ReplicaIndex,
            JitterDeltaJson: slot.JitterDeltaJson,
            ExecutedMoves: moves,
            RealizedPnlUsdt: Math.Round(realizedPnlUsdt, 8),
            MaxDrawdownPct: Math.Round(maxDrawdownPct, 4),
            SharpeEstimate: sharpeEstimate,
            OpenSymbolQuantities: openQuantities,
            LatestMarketPrices: latestPrices
        );

        return await _settlementStrategy.SettleEpisodeAsync(context, stoppingToken);
    }

    public static ParsedStrategyParams ParseStrategyPayload(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            decimal entry = root.TryGetProperty("entry_threshold", out var e) ? e.GetDecimal() : 0.60m;
            decimal sl = root.TryGetProperty("stop_loss_atr", out var s) ? s.GetDecimal() : 1.50m;
            decimal tp = root.TryGetProperty("take_profit_rr", out var t) ? t.GetDecimal() : 2.00m;
            decimal slice = root.TryGetProperty("max_slice_claim_pct", out var m) ? m.GetDecimal() : 0.25m;
            bool isPromoted = root.TryGetProperty("is_promoted_live", out var pr) && pr.ValueKind == JsonValueKind.True;
            decimal modelConf = root.TryGetProperty("confidence_score", out var cf) && cf.TryGetDecimal(out var cVal) ? cVal : 0m;
            decimal edgeBps = root.TryGetProperty("expected_return_bps", out var eb) && eb.TryGetDecimal(out var eVal) ? eVal : 0m;
            return new ParsedStrategyParams(entry, sl, tp, Math.Clamp(slice, 0.01m, 1.0m), isPromoted, modelConf, edgeBps);
        }
        catch
        {
            return new ParsedStrategyParams(0.60m, 1.50m, 2.00m, 0.25m);
        }
    }

    public static decimal ComputeIntradayAtrPct(Queue<decimal> priceWindow, decimal minAtrPct, decimal maxAtrPct)
    {
        if (priceWindow.Count < 4) return minAtrPct;

        decimal[] arr = priceWindow.ToArray();
        decimal min = decimal.MaxValue;
        decimal max = decimal.MinValue;
        decimal sum = 0m;
        decimal sumAbsTickRet = 0m;

        for (int i = 0; i < arr.Length; i++)
        {
            sum += arr[i];
            if (arr[i] < min) min = arr[i];
            if (arr[i] > max) max = arr[i];
            if (i > 0 && arr[i - 1] > 0m)
            {
                sumAbsTickRet += Math.Abs(arr[i] - arr[i - 1]) / arr[i - 1];
            }
        }

        decimal avg = sum / arr.Length;
        if (avg <= 0m) return minAtrPct;

        decimal rangePct = (max - min) / avg;
        decimal meanTickRet = sumAbsTickRet / (arr.Length - 1);
        decimal estimated = Math.Max(rangePct, meanTickRet * 6m);
        return Math.Clamp(estimated, minAtrPct, maxAtrPct);
    }

    public static bool PassesEntrySignalGate(string profileKey, decimal entryThreshold, Queue<decimal> priceWindow, decimal minRangeBps = 6.0m)
    {
        // Require at least 10 ticks on this symbol to distinguish structure from bid-ask noise
        if (priceWindow.Count < 10) return false;

        decimal[] arr = priceWindow.ToArray();
        int n = arr.Length;
        decimal current = arr[^1];
        decimal prev1 = arr[^2];
        decimal prev2 = arr[^3];

        decimal sum = 0m;
        decimal firstHalfSum = 0m;
        decimal secondHalfSum = 0m;
        int half = n / 2;
        decimal min = decimal.MaxValue;
        decimal max = decimal.MinValue;

        for (int i = 0; i < n; i++)
        {
            decimal v = arr[i];
            sum += v;
            if (i < half) firstHalfSum += v;
            else secondHalfSum += v;
            if (v < min) min = v;
            if (v > max) max = v;
        }

        decimal avg = sum / n;
        decimal range = max - min;
        if (avg <= 0m || range <= 0m) return false;

        // Chop filter: stay flat when rolling range cannot clear stop-loss friction
        decimal rangeBps = (range / avg) * 10_000m;
        if (rangeBps < minRangeBps) return false;

        decimal firstHalfAvg = firstHalfSum / half;
        decimal secondHalfAvg = secondHalfSum / (n - half);
        decimal posInRange = (current - min) / range; // 0.0 = window low, 1.0 = window high
        decimal clampedThresh = Math.Clamp(entryThreshold, 0.30m, 0.90m);
        string prof = (profileKey ?? string.Empty).Trim().ToUpperInvariant();

        bool twoTickTurnUp = current > prev1 && prev1 >= prev2;
        decimal signalScore;

        if (prof.Contains("MEAN_REVERSION"))
        {
            // Never catch falling knives: require confirmed 2-tick turn up from lower zone of rolling range
            decimal maxPos = minRangeBps >= 10.0m ? 0.42m : 0.55m;
            if (!twoTickTurnUp || posInRange > maxPos) return false;
            if (minRangeBps >= 10.0m && secondHalfAvg < firstHalfAvg * 0.9965m) return false;
            decimal oversoldScore = 1m - posInRange;
            decimal recoveryBonus = current < avg ? 0.25m : 0.05m;
            signalScore = Math.Clamp(oversoldScore * 0.75m + recoveryBonus, 0m, 1m);
        }
        else if (prof.Contains("BREAKOUT"))
        {
            // Sustained 2-tick upward push above rolling mean with constructive window slope
            bool risingTrend = secondHalfAvg >= firstHalfAvg;
            if (!twoTickTurnUp || current <= avg) return false;
            if (minRangeBps >= 10.0m && (!risingTrend || posInRange > 0.92m)) return false;
            decimal momentumBonus = risingTrend ? 0.30m : 0.05m;
            signalScore = Math.Clamp(posInRange * 0.75m + momentumBonus, 0m, 1m);
        }
        else
        {
            // BALANCED_SWING: constructive trend slope above rolling mean without chasing top 15% exhaustion
            bool constructiveTrend = current > prev1 && current > avg && secondHalfAvg > firstHalfAvg;
            if (!constructiveTrend || posInRange > 0.88m) return false;
            decimal trendStrength = Math.Clamp(((secondHalfAvg - firstHalfAvg) / avg) * 4000m, 0m, 0.35m);
            decimal midProximity = 1m - Math.Abs(posInRange - 0.65m);
            signalScore = Math.Clamp(midProximity * 0.70m + trendStrength, 0m, 1m);
        }

        return signalScore >= clampedThresh;
    }

    public static decimal ComputeAnnualizedSharpe(int count, double mean, double m2)
    {
        if (count < 2) return 0m;
        double variance = m2 / (count - 1);
        double stdDev = Math.Sqrt(Math.Max(variance, 1e-12));
        if (stdDev <= 1e-9) return 0m;
        double rawSharpe = (mean / stdDev) * Math.Sqrt(count);
        return Math.Round((decimal)Math.Clamp(rawSharpe, -10.0, 10.0), 4);
    }
}
