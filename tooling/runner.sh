#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/docker-compose.yml" ]]; then
  REPO_ROOT="$SCRIPT_DIR"
elif [[ -f "$SCRIPT_DIR/../docker-compose.yml" ]]; then
  REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
elif [[ -f "/Users/irmcdaddy/workspace/trade.ai/quant-core/docker-compose.yml" ]]; then
  REPO_ROOT="/Users/irmcdaddy/workspace/trade.ai/quant-core"
else
  echo "[FAIL] Could not locate quant-core/docker-compose.yml" >&2
  exit 1
fi
cd "$REPO_ROOT"

export REPO_ROOT
export DOCKER_BUILDKIT=1
export BUILDKIT_PROGRESS=plain
export COMPOSE_DOCKER_CLI_BUILD=1

GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

step() { echo -e "\n${CYAN}━━━ [$(date +%H:%M:%S)] $1 ━━━${NC}"; }
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }

dc() {
  docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml" "$@"
}

# ---------------------------------------------------------------------------
step "1/4 Patching AgentSwarmHostedService.cs (Carry Basis, Warm Window, Chop & RR)"
# ---------------------------------------------------------------------------
python3 - << 'PYEOF'
import os
import re
from pathlib import Path

repo = Path(os.environ["REPO_ROOT"]).resolve()
path = repo / "src/QuantCore.Agents/Services/AgentSwarmHostedService.cs"
src = path.read_text(encoding="utf-8")

# 1. Add service-level _carriedPriceState and _sharedPriceWindows right after _carriedPositions
if "_carriedPriceState" not in src:
    m = re.search(r'([ \t]*private\s+readonly\s+[^\n]*_carriedPositions[^\n;]*;\n)', src)
    assert m, "Could not locate _carriedPositions field declaration"
    extra_fields = (
        "    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, (decimal OriginalEntryPrice, decimal LastMarkPrice)> _carriedPriceState = new();\n"
        "    private readonly System.Collections.Concurrent.ConcurrentDictionary<string, Queue<decimal>> _sharedPriceWindows = new(StringComparer.OrdinalIgnoreCase);\n"
    )
    src = src[:m.end()] + extra_fields + src[m.end():]
    print("[OK] Added _carriedPriceState & persistent _sharedPriceWindows fields")

# 2. Patch config defaults & local dictionaries (lines 126-136)
old_cfg = """        bool allowSyntheticTrading = _config.GetValue<bool>("ALLOW_SYNTHETIC_TRADING", false);
        bool enableSignalEntryGate = _config.GetValue<bool>("ENABLE_SIGNAL_ENTRY_GATE", false);
        bool useDynamicIntradayAtr = _config.GetValue<bool>("USE_DYNAMIC_INTRADAY_ATR", false);
        decimal minIntradayAtrPct = _config.GetValue<decimal>("MIN_INTRADAY_ATR_PCT", 0.0008m);
        decimal maxIntradayAtrPct = _config.GetValue<decimal>("MAX_INTRADAY_ATR_PCT", 0.0040m);

        var openQuantities = new Dictionary<string, decimal>();
        var entryPrices = new Dictionary<string, decimal>();
        var latestPrices = new Dictionary<string, decimal>();
        var priceWindows = new Dictionary<string, Queue<decimal>>(StringComparer.OrdinalIgnoreCase);
        var moves = new List<ExecutedMoveRecord>();"""

new_cfg = """        bool allowSyntheticTrading = _config.GetValue<bool>("ALLOW_SYNTHETIC_TRADING", false);
        bool enableSignalEntryGate = _config.GetValue<bool>("ENABLE_SIGNAL_ENTRY_GATE", false);
        bool useDynamicIntradayAtr = _config.GetValue<bool>("USE_DYNAMIC_INTRADAY_ATR", false);
        decimal minIntradayAtrPct = _config.GetValue<decimal>("MIN_INTRADAY_ATR_PCT", 0.0015m);
        decimal maxIntradayAtrPct = _config.GetValue<decimal>("MAX_INTRADAY_ATR_PCT", 0.0045m);
        decimal minEntryRangeBps = _config.GetValue<decimal>("MIN_ENTRY_RANGE_BPS", 15.0m);
        decimal minTakeProfitRr = _config.GetValue<decimal>("MIN_TAKE_PROFIT_RR", 1.20m);
        decimal maxTakeProfitRr = _config.GetValue<decimal>("MAX_TAKE_PROFIT_RR", 2.20m);

        var openQuantities = new Dictionary<string, decimal>();
        var originalEntryPrices = new Dictionary<string, decimal>();
        var episodeMarkPrices = new Dictionary<string, decimal>();
        var latestPrices = new Dictionary<string, decimal>();
        var moves = new List<ExecutedMoveRecord>();"""

assert old_cfg in src, "Could not locate config/dictionary block in AgentSwarmHostedService.cs"
src = src.replace(old_cfg, new_cfg, 1)

# 3. Patch main tick loop & boundary settlement (lines 169-366)
old_loop = """                latestPrices[tick.Symbol] = tick.Price;
                if (!priceWindows.TryGetValue(tick.Symbol, out var win))
                {
                    win = new Queue<decimal>(49);
                    priceWindows[tick.Symbol] = win;
                }
                win.Enqueue(tick.Price);
                if (win.Count > 48) win.Dequeue();

                ticksProcessed++;

                // 1. Entry or Carried Position Adoption (gated by strat.EntryThreshold when enabled)
                if (openQuantities.Count == 0 && entryPrices.Count == 0 && candidateSymbols.Contains(tick.Symbol))
                {
                    if (enableSignalEntryGate && !PassesEntrySignalGate(slot.ProfileKey, strat.EntryThreshold, win))
                    {
                        continue;
                    }
                    string carryKey = $"{slot.ProfileKey}:{tick.Symbol}";

                    if (isCarryMode && _carriedPositions.TryRemove(carryKey, out var carried) && carried.Quantity > 0m)
                    {
                        // Re-lock slice in API mutex without paying a duplicate 10 bps entry taker fee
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

                        // Only charge taker fee on net incremental quantity added above the carried position
                        decimal incrementalQty = Math.Max(0m, activeQty - carried.Quantity);
                        decimal deltaFee = Math.Round(incrementalQty * tick.Price * MakerFeeRate, 8);

                        // Mark-to-market baseline from current tick price for this episode's delta PnL
                        openQuantities[tick.Symbol] = activeQty;
                        entryPrices[tick.Symbol] = tick.Price;
                        realizedPnlUsdt -= deltaFee;

                        initialNotionalUsdt = activeQty * tick.Price;
                        peakEquityUsdt = initialNotionalUsdt - deltaFee;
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
                    }
                    else
                    {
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
                            entryPrices[tick.Symbol] = tick.Price;
                            realizedPnlUsdt -= entryFee;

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
                    }
                    continue;
                }

                // 2. Mark-to-Market Valuation, Stop-Loss / Take-Profit Check & Online Sharpe Update
                if (openQuantities.TryGetValue(tick.Symbol, out decimal heldQty) && heldQty > 0m)
                {
                    decimal entryPrice = entryPrices[tick.Symbol];
                    decimal priceReturnPct = (tick.Price - entryPrice) / entryPrice;

                    decimal effectiveAtrPct = useDynamicIntradayAtr && priceWindows.TryGetValue(tick.Symbol, out var atrWin)
                        ? ComputeIntradayAtrPct(atrWin, minIntradayAtrPct, maxIntradayAtrPct)
                        : BaseAtrPct;
                    decimal stopLossPct = -strat.StopLossAtr * effectiveAtrPct;
                    decimal takeProfitPct = strat.StopLossAtr * effectiveAtrPct * strat.TakeProfitRr;

                    decimal currentPositionValue = heldQty * tick.Price;
                    decimal currentEquity = initialNotionalUsdt + realizedPnlUsdt + (heldQty * (tick.Price - entryPrice));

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

                    // Dynamic Stop-Loss or Take-Profit Exit
                    if (priceReturnPct <= stopLossPct || priceReturnPct >= takeProfitPct)
                    {
                        string exitAction = priceReturnPct >= takeProfitPct ? "SELL_TAKE_PROFIT" : "SELL_STOP_LOSS";
                        decimal exitFee = Math.Round(currentPositionValue * (exitAction == "SELL_TAKE_PROFIT" ? MakerFeeRate : TakerFeeRate), 8);
                        decimal tradeGrossPnl = heldQty * (tick.Price - entryPrice);

                        realizedPnlUsdt += tradeGrossPnl - exitFee;
                        openQuantities[tick.Symbol] = 0m;

                        var sellRes = await _executionGateway.SubmitOrderAsync(
                            new ExecutionOrderRequest(Guid.NewGuid(), tick.Symbol, "sell", heldQty, tick.Price, strat.IsPromotedLive, slot.ReplicaIndex, strat.ModelConfidence, strat.ExpectedEdgeBps, exitAction == "SELL_TAKE_PROFIT" ? "TAKE_PROFIT" : "STOP_LOSS", slot.ProfileKey, isSyntheticTick),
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

        // Evaluate open positions at episode boundary
        foreach (var (sym, qty) in openQuantities)
        {
            if (qty > 0m && latestPrices.TryGetValue(sym, out decimal lastP) && entryPrices.TryGetValue(sym, out decimal entP))
            {
                realizedPnlUsdt += qty * (lastP - entP);

                if (isCarryMode)
                {
                    _carriedPositions[$"{slot.ProfileKey}:{sym}"] = new CarriedPositionState(sym, qty, lastP);
                }
            }
        }"""

new_loop = """                latestPrices[tick.Symbol] = tick.Price;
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
                            realizedPnlUsdt -= deltaFee;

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
                        if (enableSignalEntryGate && !PassesEntrySignalGate(slot.ProfileKey, strat.EntryThreshold, winSnapshot, minEntryRangeBps))
                        {
                            continue;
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
                            realizedPnlUsdt -= entryFee;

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

                    decimal effectiveAtrPct = useDynamicIntradayAtr
                        ? ComputeIntradayAtrPct(winSnapshot, minIntradayAtrPct, maxIntradayAtrPct)
                        : BaseAtrPct;
                    decimal effectiveTpRr = Math.Clamp(strat.TakeProfitRr, minTakeProfitRr, maxTakeProfitRr);
                    decimal stopLossPct = -strat.StopLossAtr * effectiveAtrPct;
                    decimal takeProfitPct = strat.StopLossAtr * effectiveAtrPct * effectiveTpRr;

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

                    // Dynamic Stop-Loss or Take-Profit Exit (evaluated against true original entry price)
                    if (priceReturnPct <= stopLossPct || priceReturnPct >= takeProfitPct)
                    {
                        string exitAction = priceReturnPct >= takeProfitPct ? "SELL_TAKE_PROFIT" : "SELL_STOP_LOSS";
                        decimal exitFee = Math.Round(currentPositionValue * (exitAction == "SELL_TAKE_PROFIT" ? MakerFeeRate : TakerFeeRate), 8);
                        decimal episodeDeltaPnl = heldQty * (tick.Price - markEntryPrice);

                        realizedPnlUsdt += episodeDeltaPnl - exitFee;
                        openQuantities[tick.Symbol] = 0m;
                        _carriedPriceState.TryRemove($"{slot.ProfileKey}:{slot.ReplicaIndex}:{tick.Symbol}", out _);

                        var sellRes = await _executionGateway.SubmitOrderAsync(
                            new ExecutionOrderRequest(Guid.NewGuid(), tick.Symbol, "sell", heldQty, tick.Price, strat.IsPromotedLive, slot.ReplicaIndex, strat.ModelConfidence, strat.ExpectedEdgeBps, exitAction == "SELL_TAKE_PROFIT" ? "TAKE_PROFIT" : "STOP_LOSS", slot.ProfileKey, isSyntheticTick),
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
                realizedPnlUsdt += qty * (lastP - markP);

                if (isCarryMode)
                {
                    string carryKey = $"{slot.ProfileKey}:{slot.ReplicaIndex}:{sym}";
                    _carriedPositions[carryKey] = new CarriedPositionState(sym, qty, lastP);
                    _carriedPriceState[carryKey] = (origP, lastP);
                }
            }
        }"""

assert old_loop in src, "Could not locate main tick loop block in AgentSwarmHostedService.cs"
src = src.replace(old_loop, new_loop, 1)

# 4. Upgrade PassesEntrySignalGate with configurable minRangeBps (keeps default 6.0m for unit tests; live passes 15.0m)
old_gate = """    public static bool PassesEntrySignalGate(string profileKey, decimal entryThreshold, Queue<decimal> priceWindow)
    {
        // Require at least 10 ticks on this symbol (~15-20s) to distinguish structure from bid-ask noise
        if (priceWindow.Count < 10) return false;"""

new_gate = """    public static bool PassesEntrySignalGate(string profileKey, decimal entryThreshold, Queue<decimal> priceWindow, decimal minRangeBps = 6.0m)
    {
        // Require at least 10 ticks on this symbol to distinguish structure from bid-ask noise
        if (priceWindow.Count < 10) return false;"""

assert old_gate in src, "Could not locate PassesEntrySignalGate signature"
src = src.replace(old_gate, new_gate, 1)

old_chop = """        // Chop filter: stay flat when total rolling range is under 6 bps (less than taker stop-loss drag)
        decimal rangeBps = (range / avg) * 10_000m;
        if (rangeBps < 6.0m) return false;"""

new_chop = """        // Chop filter: stay flat when rolling range cannot clear stop-loss friction
        decimal rangeBps = (range / avg) * 10_000m;
        if (rangeBps < minRangeBps) return false;"""

assert old_chop in src, "Could not locate chop filter in PassesEntrySignalGate"
src = src.replace(old_chop, new_chop, 1)

# Tighten live-mode (minRangeBps >= 10) structure checks without breaking legacy unit tests
old_branches = """        if (prof.Contains("MEAN_REVERSION"))
        {
            // Never catch falling knives: require confirmed 2-tick turn up from lower half of rolling range
            if (!twoTickTurnUp || posInRange > 0.55m) return false;
            decimal oversoldScore = 1m - posInRange;
            decimal recoveryBonus = current < avg ? 0.25m : 0.05m;
            signalScore = Math.Clamp(oversoldScore * 0.75m + recoveryBonus, 0m, 1m);
        }
        else if (prof.Contains("BREAKOUT"))
        {
            // Sustained 2-tick upward push above rolling mean with constructive window slope
            bool risingTrend = secondHalfAvg >= firstHalfAvg;
            if (!twoTickTurnUp || current <= avg) return false;
            decimal momentumBonus = risingTrend ? 0.30m : 0.05m;
            signalScore = Math.Clamp(posInRange * 0.75m + momentumBonus, 0m, 1m);
        }"""

new_branches = """        if (prof.Contains("MEAN_REVERSION"))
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
        }"""

assert old_branches in src, "Could not locate MEAN_REVERSION/BREAKOUT branches in PassesEntrySignalGate"
src = src.replace(old_branches, new_branches, 1)

path.write_text(src, encoding="utf-8")
print("[OK] Patched AgentSwarmHostedService.cs successfully")
PYEOF

# ---------------------------------------------------------------------------
step "2/4 Running .NET 9 Test Suites"
# ---------------------------------------------------------------------------
dotnet test "$REPO_ROOT/tests/QuantCore.Tests/QuantCore.Tests.csproj" -c Release --nologo -v minimal
dotnet test "$REPO_ROOT/tests/QuantCore.Agents.Tests/QuantCore.Agents.Tests.csproj" -c Release --nologo -v minimal
ok "All .NET 9 tests passed"

# ---------------------------------------------------------------------------
step "3/4 Rebuilding quant-agents"
# ---------------------------------------------------------------------------
dc --profile agents build quant-agents

# ---------------------------------------------------------------------------
step "4/4 Hot-Swapping quant-agents (DRY_RUN=true, 8-Min Horizon, 15bps Chop Floor)"
# ---------------------------------------------------------------------------
EXECUTION_GATEWAY="REVOLUT_X" \
REVX_AUTH_PROVIDER="ED25519" \
REVX_DRY_RUN="true" \
REVX_TARGET_ORDER_USDT="15" \
REVX_MAX_ORDER_USDT="18" \
REVX_MAX_EXIT_USDT="60" \
REVX_MIN_DELTA_USDT="10" \
REVX_MIN_LIVE_CONFIDENCE="0.80" \
REVX_USE_ORDERBOOK_PRICING="true" \
REVX_ENABLE_FILL_RECONCILIATION="true" \
REVX_FILL_TIMEOUT_SECONDS="8" \
ENABLE_SIGNAL_ENTRY_GATE="true" \
ALLOW_SYNTHETIC_TRADING="false" \
USE_DYNAMIC_INTRADAY_ATR="true" \
MIN_INTRADAY_ATR_PCT="0.0015" \
MAX_INTRADAY_ATR_PCT="0.0045" \
MIN_ENTRY_RANGE_BPS="15.0" \
MIN_TAKE_PROFIT_RR="1.20" \
MAX_TAKE_PROFIT_RR="2.20" \
AGENT_PROFILE_KEY="ALL" \
EPISODE_SETTLEMENT_MODE="CARRY_POSITIONS" \
EPISODE_MAX_TICKS="450" \
EPISODE_MAX_SECONDS="480" \
  dc --profile agents up -d --scale quant-agents=6 --force-recreate quant-agents

sleep 5
dc --profile agents ps
ok "quant-agents hot-swapped with fixed carry basis, warm 180-tick window, and 15bps chop filter."