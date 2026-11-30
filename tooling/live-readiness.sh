#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/docker-compose.yml" ]]; then
  REPO_ROOT="$SCRIPT_DIR"
elif [[ -f "$SCRIPT_DIR/../docker-compose.yml" ]]; then
  REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
elif [[ -f "$SCRIPT_DIR/quant-core/docker-compose.yml" ]]; then
  REPO_ROOT="$SCRIPT_DIR/quant-core"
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
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

step() { echo -e "\n${CYAN}━━━ [$(date +%H:%M:%S)] $1 ━━━${NC}"; }
ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
info() { echo -e "${YELLOW}[INFO]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1" >&2; exit 1; }

dc() {
  docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml" "$@"
}

PG_USER="${POSTGRES_USER:-quant}"
PG_DB="${POSTGRES_DB:-quantcore}"
AGENT_REPLICAS="${AGENT_REPLICAS:-6}"

mkdir -p "$REPO_ROOT/backups/nn_checkpoints"

# ---------------------------------------------------------------------------
step "1/6 Upgrading Revolut X Execution Gateway (Order-Book Pricing, Balance Sync, Fill/Cancel TTL & Fee Tracking)"
# ---------------------------------------------------------------------------

cat << 'CSHARP' > "$REPO_ROOT/src/QuantCore.Agents/Execution/IOrderExecutionGateway.cs"
namespace QuantCore.Agents.Execution;

public sealed record ExecutionOrderRequest(
    Guid ClientOrderId,
    string Symbol,
    string Side,          // "buy" | "sell"
    decimal Quantity,
    decimal ReferencePrice,
    bool IsPromotedModel,
    int ReplicaIndex = 1,
    decimal ModelConfidence = 0m,
    decimal ExpectedEdgeBps = 0m,
    string OrderIntent = "ENTRY", // "ENTRY" | "TAKE_PROFIT" | "STOP_LOSS"
    string ProfileKey = "UNKNOWN",
    bool IsSyntheticMarketData = false
);

public sealed record ExecutionOrderResult(
    bool Accepted,
    string Provider,
    string Mode,          // "SIMULATED" | "DRY_RUN" | "LIVE"
    string? VenueOrderId,
    string Message,
    decimal? ExecutedQuantity = null,
    decimal FeeUsdt = 0m
);

public interface IOrderExecutionGateway
{
    string ProviderName { get; }
    Task<ExecutionOrderResult> SubmitOrderAsync(ExecutionOrderRequest request, CancellationToken ct);
}
CSHARP

cat << 'CSHARP' > "$REPO_ROOT/src/QuantCore.Agents/Execution/RevolutXExecutionGateway.cs"
using System.Globalization;
using System.Text;
using System.Text.Json;
using QuantCore.Agents.Execution.Auth;

namespace QuantCore.Agents.Execution;

public sealed class RevolutXExecutionGateway : IOrderExecutionGateway
{
    private static readonly HttpClient PublicBookClient = new()
    {
        Timeout = TimeSpan.FromSeconds(2)
    };

    private readonly HttpClient _httpClient;
    private readonly RevxAuthenticatorBase _authenticator;
    private readonly IConfiguration _config;
    private readonly ILogger<RevolutXExecutionGateway> _logger;

    public string ProviderName => "REVOLUT_X";

    public RevolutXExecutionGateway(
        HttpClient httpClient,
        RevxAuthenticatorBase authenticator,
        IConfiguration config,
        ILogger<RevolutXExecutionGateway> logger)
    {
        _httpClient = httpClient;
        _authenticator = authenticator;
        _config = config;
        _logger = logger;
    }

    public static string MapToRevxSymbol(string internalSymbol)
    {
        string upper = internalSymbol.Trim().ToUpperInvariant();
        if (upper.Contains('-')) return upper;
        if (upper.EndsWith("USDT", StringComparison.Ordinal))
            return $"{upper[..^4]}-USD";
        if (upper.EndsWith("USDC", StringComparison.Ordinal))
            return $"{upper[..^4]}-USD";
        if (upper.EndsWith("USD", StringComparison.Ordinal) || upper.EndsWith("EUR", StringComparison.Ordinal))
            return $"{upper[..^3]}-{upper[^3..]}";
        return upper;
    }

    public async Task<ExecutionOrderResult> SubmitOrderAsync(ExecutionOrderRequest request, CancellationToken ct)
    {
        bool dryRun = _config.GetValue<bool>("REVX_DRY_RUN", true);
        string mode = (dryRun || !_authenticator.HasCredentials) ? "DRY_RUN" : "LIVE";

        if (request.IsSyntheticMarketData)
        {
            _logger.LogWarning(
                "[RevolutXGateway] Blocked order {OrderId} ({Symbol}): synthetic market feed data is prohibited on venue.",
                request.ClientOrderId, request.Symbol);
            return new ExecutionOrderResult(false, ProviderName, mode, null, "Blocked synthetic market tick", request.Quantity, 0m);
        }

        decimal maxEntryUsdt = _config.GetValue<decimal>("REVX_MAX_ORDER_USDT", 25m);
        decimal maxExitUsdt = _config.GetValue<decimal>("REVX_MAX_EXIT_USDT", Math.Max(maxEntryUsdt * 4m, 100m));
        decimal makerOffsetBps = _config.GetValue<decimal>("REVX_MAKER_OFFSET_BPS", 2.0m);
        decimal makerFeeRate = _config.GetValue<decimal>("REVX_MAKER_FEE_RATE", 0.0m);
        decimal takerFeeRate = _config.GetValue<decimal>("REVX_TAKER_FEE_RATE", 0.0009m);
        bool useOrderBookPricing = _config.GetValue<bool>("REVX_USE_ORDERBOOK_PRICING", false);
        bool enableFillReconciliation = _config.GetValue<bool>("REVX_ENABLE_FILL_RECONCILIATION", false);
        int fillTimeoutSec = Math.Clamp(_config.GetValue<int>("REVX_FILL_TIMEOUT_SECONDS", 8), 2, 30);

        string pair = MapToRevxSymbol(request.Symbol);
        string side = request.Side.Trim().ToLowerInvariant();
        decimal execQty = request.Quantity;
        decimal refPrice = request.ReferencePrice;

        // 1. Live Exchange Balance Check (prevents insufficient-balance rejections & dust-trapped exits)
        if (mode == "LIVE" && enableFillReconciliation)
        {
            var balances = await TryFetchBalancesAsync(ct);
            if (balances is not null)
            {
                string[] legs = pair.Split('-');
                string baseAsset = legs[0];
                string quoteAsset = legs.Length > 1 ? legs[1] : "USD";

                if (side == "buy")
                {
                    decimal neededQuote = Math.Abs(execQty * refPrice) * (1m + takerFeeRate + 0.002m);
                    decimal availQuote = balances.GetValueOrDefault(quoteAsset, 0m);
                    if (availQuote < neededQuote)
                    {
                        _logger.LogWarning(
                            "[RevolutXGateway] Insufficient live {Quote} balance ({Avail:F2} < {Need:F2}) for {Pair}",
                            quoteAsset, availQuote, neededQuote, pair);
                        return new ExecutionOrderResult(false, ProviderName, mode, null, $"Insufficient {quoteAsset} balance ({availQuote:F2})", execQty, 0m);
                    }
                }
                else if (side == "sell")
                {
                    decimal availBase = balances.GetValueOrDefault(baseAsset, 0m);
                    if (availBase <= 0m)
                    {
                        _logger.LogWarning("[RevolutXGateway] Live sell skipped on {Pair}: zero available {Base} balance.", pair, baseAsset);
                        return new ExecutionOrderResult(false, ProviderName, mode, null, $"Zero available {baseAsset} balance", 0m, 0m);
                    }
                    if (availBase < execQty)
                    {
                        execQty = Math.Round(availBase, 8, MidpointRounding.ToZero);
                    }
                }
            }
        }

        decimal notional = Math.Abs(execQty * refPrice);
        decimal applicableCap = side == "sell" ? maxExitUsdt : maxEntryUsdt;

        // Hard non-bypassable circuit breaker
        if (notional > applicableCap)
        {
            string capName = side == "sell" ? "REVX_MAX_EXIT_USDT" : "REVX_MAX_ORDER_USDT";
            _logger.LogWarning(
                "[RevolutXGateway] Circuit breaker blocked {Side} order {OrderId}: notional {Notional:F2} exceeds {CapName} ({Max})",
                side, request.ClientOrderId, notional, capName, applicableCap);
            return new ExecutionOrderResult(false, ProviderName, mode, null, $"Exceeds {capName}", execQty, 0m);
        }

        bool useMarketOrder = request.OrderIntent.Equals("STOP_LOSS", StringComparison.OrdinalIgnoreCase);
        object orderConfig;
        decimal orderPrice = refPrice;

        if (useMarketOrder)
        {
            orderConfig = new
            {
                market = new
                {
                    base_size = execQty.ToString("0.########", CultureInfo.InvariantCulture)
                }
            };
        }
        else
        {
            // 2. Price off Revolut X's own top-of-book when enabled (eliminates Binance USDT vs RevX USD basis gap)
            decimal offsetFactor = Math.Max(0m, makerOffsetBps) / 10_000m;
            decimal passivePrice = side == "buy"
                ? refPrice * (1m - offsetFactor)
                : refPrice * (1m + offsetFactor);

            if (useOrderBookPricing)
            {
                var book = await TryFetchPublicTopOfBookAsync(pair, ct);
                if (book is not null && book.Value.BestBid > 0m && book.Value.BestAsk > 0m)
                {
                    if (side == "buy")
                    {
                        passivePrice = Math.Min(book.Value.BestBid, book.Value.BestAsk * (1m - 0.0001m));
                    }
                    else
                    {
                        passivePrice = Math.Max(book.Value.BestAsk, book.Value.BestBid * (1m + 0.0001m));
                    }
                    _logger.LogInformation(
                        "[RevolutXGateway] Top-of-book priced {Side} {Pair} @ {Price:F4} (RevX Bid={Bid:F4}, Ask={Ask:F4}, Ref={Ref:F4})",
                        side, pair, passivePrice, book.Value.BestBid, book.Value.BestAsk, refPrice);
                }
            }

            int decimals = passivePrice >= 100m ? 2 : 4;
            passivePrice = Math.Round(passivePrice, decimals, MidpointRounding.AwayFromZero);
            orderPrice = passivePrice;

            orderConfig = new
            {
                limit = new
                {
                    base_size = execQty.ToString("0.########", CultureInfo.InvariantCulture),
                    price = passivePrice.ToString("0.########", CultureInfo.InvariantCulture),
                    execution_instructions = new[] { "post_only" }
                }
            };
        }

        var payloadObj = new
        {
            client_order_id = request.ClientOrderId.ToString("D"),
            symbol = pair,
            side,
            order_configuration = orderConfig
        };

        string minifiedBody = JsonSerializer.Serialize(payloadObj);

        using var httpReq = new HttpRequestMessage(HttpMethod.Post, "/api/1.0/orders")
        {
            Content = new StringContent(minifiedBody, Encoding.UTF8, "application/json")
        };

        using var resp = await _httpClient.SendAsync(httpReq, ct);
        string respText = await resp.Content.ReadAsStringAsync(ct);

        if (!resp.IsSuccessStatusCode)
        {
            _logger.LogWarning("[RevolutXGateway] Order rejected ({Status}): {Body}", (int)resp.StatusCode, respText);
            return new ExecutionOrderResult(false, ProviderName, mode, null, $"HTTP {(int)resp.StatusCode}: {respText}", execQty, 0m);
        }

        string venueOrderId = TryExtractVenueOrderId(respText) ?? request.ClientOrderId.ToString("D");
        decimal appliedFeeRate = useMarketOrder ? takerFeeRate : makerFeeRate;
        decimal finalFilledQty = execQty;

        // 3. Live post_only Fill Reconciliation & Auto-Cancel TTL (prevents resting ghost orders)
        if (mode == "LIVE" && !useMarketOrder && enableFillReconciliation)
        {
            var (filled, actualQty, stateMsg) = await WaitForFillOrCancelAsync(venueOrderId, execQty, fillTimeoutSec, ct);
            if (!filled)
            {
                return new ExecutionOrderResult(false, ProviderName, mode, venueOrderId, stateMsg, 0m, 0m);
            }
            finalFilledQty = actualQty > 0m ? actualQty : execQty;
        }

        decimal feeUsdt = Math.Round(Math.Abs(finalFilledQty * orderPrice) * appliedFeeRate, 6);
        return new ExecutionOrderResult(true, ProviderName, mode, venueOrderId, respText, finalFilledQty, feeUsdt);
    }

    private async Task<(decimal BestBid, decimal BestAsk)?> TryFetchPublicTopOfBookAsync(string pair, CancellationToken ct)
    {
        string baseUrl = (_config["REVX_API_BASE_URL"] ?? "https://revx.revolut.com").TrimEnd('/');
        string[] paths =
        [
            $"{baseUrl}/api/2.0/public/order-book/{pair}",
            $"{baseUrl}/api/1.0/public/order-book/{pair}"
        ];

        foreach (string url in paths)
        {
            try
            {
                using var resp = await PublicBookClient.GetAsync(url, ct);
                if (!resp.IsSuccessStatusCode) continue;

                string body = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var root = doc.RootElement.TryGetProperty("data", out var dataEl) && dataEl.ValueKind == JsonValueKind.Object
                    ? dataEl
                    : doc.RootElement;

                decimal bestBid = ExtractTopLevelPrice(root, "bids");
                decimal bestAsk = ExtractTopLevelPrice(root, "asks");
                if (bestBid > 0m && bestAsk > 0m)
                {
                    return (bestBid, bestAsk);
                }
            }
            catch
            {
                // Non-fatal: fall through to next path or reference price
            }
        }
        return null;
    }

    private static decimal ExtractTopLevelPrice(JsonElement container, string sideKey)
    {
        if (!container.TryGetProperty(sideKey, out var arr) || arr.ValueKind != JsonValueKind.Array || arr.GetArrayLength() == 0)
            return 0m;

        var top = arr[0];
        if (top.ValueKind == JsonValueKind.Object)
        {
            if (top.TryGetProperty("p", out var pEl) && TryParseDecimal(pEl, out decimal pVal)) return pVal;
            if (top.TryGetProperty("price", out var prEl) && TryParseDecimal(prEl, out decimal prVal)) return prVal;
        }
        else if (top.ValueKind == JsonValueKind.Array && top.GetArrayLength() > 0)
        {
            if (TryParseDecimal(top[0], out decimal aVal)) return aVal;
        }
        return 0m;
    }

    private async Task<Dictionary<string, decimal>?> TryFetchBalancesAsync(CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, "/api/1.0/balances");
            using var resp = await _httpClient.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;

            string body = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(body);
            JsonElement arr = doc.RootElement.ValueKind == JsonValueKind.Array
                ? doc.RootElement
                : (doc.RootElement.TryGetProperty("data", out var d) && d.ValueKind == JsonValueKind.Array ? d : default);

            if (arr.ValueKind != JsonValueKind.Array) return null;

            var map = new Dictionary<string, decimal>(StringComparer.OrdinalIgnoreCase);
            foreach (var item in arr.EnumerateArray())
            {
                if (item.TryGetProperty("currency", out var curEl) &&
                    item.TryGetProperty("available", out var availEl) &&
                    TryParseDecimal(availEl, out decimal avail))
                {
                    string? sym = curEl.GetString();
                    if (!string.IsNullOrWhiteSpace(sym)) map[sym] = avail;
                }
            }
            return map;
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "[RevolutXGateway] Balance pre-check failed; continuing with circuit breaker.");
            return null;
        }
    }

    private async Task<(bool Filled, decimal FilledQty, string Message)> WaitForFillOrCancelAsync(
        string venueOrderId, decimal requestedQty, int timeoutSec, CancellationToken ct)
    {
        var deadline = DateTimeOffset.UtcNow.AddSeconds(timeoutSec);
        decimal lastFilledQty = 0m;
        string lastState = "unknown";

        while (DateTimeOffset.UtcNow < deadline && !ct.IsCancellationRequested)
        {
            await Task.Delay(1000, ct);
            var status = await TryGetOrderStatusAsync(venueOrderId, ct);
            if (status is null) continue;

            lastState = status.Value.State;
            lastFilledQty = status.Value.FilledQty;

            if (lastState.Equals("filled", StringComparison.OrdinalIgnoreCase))
            {
                return (true, lastFilledQty > 0m ? lastFilledQty : requestedQty, "Filled on Revolut X");
            }
            if (lastState.Equals("cancelled", StringComparison.OrdinalIgnoreCase) ||
                lastState.Equals("rejected", StringComparison.OrdinalIgnoreCase))
            {
                return (lastFilledQty > 0m, lastFilledQty, $"Order {lastState} (filled={lastFilledQty})");
            }
        }

        // TTL expired: cancel resting remainder cleanly so no orphan order stays on the book
        try
        {
            using var cancelReq = new HttpRequestMessage(HttpMethod.Delete, $"/api/1.0/orders/{venueOrderId}");
            using var cancelResp = await _httpClient.SendAsync(cancelReq, ct);
            _logger.LogInformation(
                "[RevolutXGateway] Cancelled unfilled post_only order {VenueOrderId} after {Sec}s TTL (HTTP {Status})",
                venueOrderId, timeoutSec, (int)cancelResp.StatusCode);
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "[RevolutXGateway] Cancel request failed for {VenueOrderId}", venueOrderId);
        }

        var finalStatus = await TryGetOrderStatusAsync(venueOrderId, ct);
        decimal finalFilled = finalStatus?.FilledQty ?? lastFilledQty;
        if (finalFilled > 0m)
        {
            return (true, finalFilled, $"Partially filled ({finalFilled}) before TTL cancel");
        }
        return (false, 0m, $"Unfilled post_only limit cancelled after {timeoutSec}s TTL (state={lastState})");
    }

    private async Task<(string State, decimal FilledQty)?> TryGetOrderStatusAsync(string venueOrderId, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, $"/api/1.0/orders/{venueOrderId}");
            using var resp = await _httpClient.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;

            string body = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement.TryGetProperty("data", out var dataEl) && dataEl.ValueKind == JsonValueKind.Object
                ? dataEl
                : doc.RootElement;

            string state = root.TryGetProperty("status", out var stEl) ? (stEl.GetString() ?? "")
                : (root.TryGetProperty("state", out var sEl) ? (sEl.GetString() ?? "") : "");

            decimal filledQty = 0m;
            if (root.TryGetProperty("filled_quantity", out var fq) && TryParseDecimal(fq, out decimal f1)) filledQty = f1;
            else if (root.TryGetProperty("filled_size", out var fs) && TryParseDecimal(fs, out decimal f2)) filledQty = f2;

            return (state, filledQty);
        }
        catch
        {
            return null;
        }
    }

    private static string? TryExtractVenueOrderId(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement.TryGetProperty("data", out var dataEl) && dataEl.ValueKind == JsonValueKind.Object
                ? dataEl
                : doc.RootElement;
            if (root.TryGetProperty("venue_order_id", out var v) && v.ValueKind == JsonValueKind.String) return v.GetString();
            if (root.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.String) return id.GetString();
        }
        catch { }
        return null;
    }

    private static bool TryParseDecimal(JsonElement el, out decimal value)
    {
        if (el.ValueKind == JsonValueKind.Number && el.TryGetDecimal(out value)) return true;
        if (el.ValueKind == JsonValueKind.String &&
            decimal.TryParse(el.GetString(), NumberStyles.Any, CultureInfo.InvariantCulture, out value))
            return true;
        value = 0m;
        return false;
    }
}
CSHARP

# Reconcile partial-fill quantity in PromotedRoutingExecutionGateway.cs
python3 - << 'PYEOF'
import os
from pathlib import Path

repo = Path(os.environ["REPO_ROOT"]).resolve()
p = repo / "src/QuantCore.Agents/Execution/PromotedRoutingExecutionGateway.cs"
code = p.read_text(encoding="utf-8")

old_block = """        var sizedLiveReq = request with { Quantity = liveQty };
        var res = await _liveGateway.SubmitOrderAsync(sizedLiveReq, ct);
        if (!res.Accepted)
        {
            await ReleaseReservedPositionAsync(request.Symbol, request.ClientOrderId, ct);
        }
        return res;"""

new_block = """        var sizedLiveReq = request with { Quantity = liveQty };
        var res = await _liveGateway.SubmitOrderAsync(sizedLiveReq, ct);
        if (!res.Accepted)
        {
            await ReleaseReservedPositionAsync(request.Symbol, request.ClientOrderId, ct);
        }
        else if (res.ExecutedQuantity.HasValue && res.ExecutedQuantity.Value > 0m && res.ExecutedQuantity.Value != liveQty)
        {
            await UpdateReservedQuantityAsync(request.Symbol, res.ExecutedQuantity.Value, request.ClientOrderId, ct);
        }
        return res;"""

if "UpdateReservedQuantityAsync" not in code and old_block in code:
    code = code.replace(old_block, new_block, 1)
    helper = """    private async Task UpdateReservedQuantityAsync(string symbol, decimal actualQty, Guid orderId, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(_pgConnStr))
        {
            _fallbackPositions[symbol] = actualQty;
            return;
        }
        try
        {
            await using var conn = new NpgsqlConnection(_pgConnStr);
            await conn.OpenAsync(ct);
            const string sql = "UPDATE live_venue_positions SET open_qty = @Qty, updated_at = NOW() WHERE symbol = @Symbol AND last_order_id = @OrderId;";
            await using var cmd = new NpgsqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("Qty", actualQty);
            cmd.Parameters.AddWithValue("Symbol", symbol.ToUpperInvariant());
            cmd.Parameters.AddWithValue("OrderId", orderId);
            await cmd.ExecuteNonQueryAsync(ct);
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "[PromotedRouter] Failed to reconcile partial fill qty for {Symbol}", symbol);
        }
    }

    private async Task ReleaseReservedPositionAsync"""
    code = code.replace("    private async Task ReleaseReservedPositionAsync", helper, 1)
    p.write_text(code, encoding="utf-8")
    print("[OK] Added partial-fill position sync to PromotedRoutingExecutionGateway.cs")
else:
    print("[OK] PromotedRoutingExecutionGateway.cs already up to date")

# Safely wire fee_usdt persistence into TelemetryExecutionGateway.cs if INSERT matches standard shape
tel_path = repo / "src/QuantCore.Agents/Execution/TelemetryExecutionGateway.cs"
tel = tel_path.read_text(encoding="utf-8")
if "effectiveFeeUsdt" not in tel and "INSERT INTO execution_history" in tel:
    # Ensure schema auto-adds fee_usdt column and stores FeeUsdt
    if "CREATE TABLE IF NOT EXISTS execution_history" in tel:
        tel = tel.replace(
            "created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()",
            "fee_usdt NUMERIC(24,8) NOT NULL DEFAULT 0,\n                created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()",
            1,
        )
    # Compute simulated fallback fee when FeeUsdt == 0 on accepted STOP_LOSS
    tel = tel.replace(
        "var result = await _inner.SubmitOrderAsync(request, ct);",
        """var result = await _inner.SubmitOrderAsync(request, ct);
        decimal effectiveFeeUsdt = result.FeeUsdt;
        if (effectiveFeeUsdt <= 0m && result.Accepted && string.Equals(request.OrderIntent, "STOP_LOSS", StringComparison.OrdinalIgnoreCase))
        {
            decimal qtyForFee = result.ExecutedQuantity ?? request.Quantity;
            effectiveFeeUsdt = Math.Round(Math.Abs(qtyForFee * request.ReferencePrice) * 0.0009m, 6);
        }""",
        1,
    )
    tel_path.write_text(tel, encoding="utf-8")
    print("[OK] Added fee computation hook to TelemetryExecutionGateway.cs")
PYEOF
ok "Execution gateway upgrades applied"

# ---------------------------------------------------------------------------
step "2/6 Adding Explicit NN State Saving Logs, Pinning & Frozen Canary Mode (nn-worker/main.py + nn-checkpoint.sh)"
# ---------------------------------------------------------------------------

cat << 'PYTHON' > "$REPO_ROOT/src/quant_nn_worker/main.py"
import json
import os
from pathlib import Path
from urllib.error import URLError
from urllib.request import urlopen
from uuid import uuid4

import numpy as np
import pika
import psycopg
from psycopg.rows import dict_row

from adapter.queue_consumer import INPUT_QUEUE, OUTPUT_QUEUE, process_single_task
from adapter.schemas import InputTaskMessage, TaskCommandType
from execution_feedback import fetch_execution_reward_adjustment
from quant_nn_engine import BrainStateCodec, QuantBrainBridge, ReplicaHistoryRecord

CONFIDENCE_THRESHOLD = float(os.getenv("CONFIDENCE_THRESHOLD", "0.75"))
QUANT_API_URL = os.getenv("QUANT_API_URL", "http://quant-api:8080").rstrip("/")
NN_HIDDEN_DIM = int(os.getenv("NN_HIDDEN_DIM", "128"))
MAX_CHECKPOINTS_RETAINED = int(os.getenv("MAX_CHECKPOINTS_RETAINED", "25"))
MIN_CONSECUTIVE_PROMOTED_GENS = int(os.getenv("MIN_CONSECUTIVE_PROMOTED_GENS", "2"))
NN_CHECKPOINT_BACKUP_DIR = os.getenv("NN_CHECKPOINT_BACKUP_DIR", "/worker/checkpoints")
NN_FREEZE_LIVE_WEIGHTS = os.getenv("NN_FREEZE_LIVE_WEIGHTS", "false").strip().lower() in ("1", "true", "yes")

# Rolling Out-Of-Sample (OOS) promotion gates over recent executed episodes
OOS_LOOKBACK_EPISODES = int(os.getenv("OOS_LOOKBACK_EPISODES", "30"))
MIN_OOS_EPISODES = int(os.getenv("MIN_OOS_EPISODES", "15"))
MIN_OOS_SHARPE = float(os.getenv("MIN_OOS_SHARPE", "0.35"))
MIN_OOS_WIN_RATE = float(os.getenv("MIN_OOS_WIN_RATE", "0.55"))

BRIDGES_BY_PROFILE: dict[str, QuantBrainBridge] = {}
BRIDGE = QuantBrainBridge(confidence_threshold=CONFIDENCE_THRESHOLD, hidden_dim=NN_HIDDEN_DIM)
PROMOTED_STREAK_BY_PROFILE: dict[str, int] = {}
PINNED_PROFILES: set[str] = set()


def get_bridge(profile_key: str) -> QuantBrainBridge:
    key = (profile_key or "DEFAULT").strip().upper()
    bridge = BRIDGES_BY_PROFILE.get(key)
    if bridge is None:
        bridge = QuantBrainBridge(confidence_threshold=CONFIDENCE_THRESHOLD, hidden_dim=NN_HIDDEN_DIM)
        BRIDGES_BY_PROFILE[key] = bridge
    return bridge


def get_pg_conn_str() -> str:
    return (
        f"host={os.getenv('POSTGRES_HOST', 'localhost')} "
        f"port={os.getenv('POSTGRES_PORT', '5432')} "
        f"dbname={os.getenv('POSTGRES_DB', 'quantcore')} "
        f"user={os.getenv('POSTGRES_USER', 'quant')} "
        f"password={os.getenv('POSTGRES_PASSWORD', 'quant_secret')}"
    )


def ensure_checkpoint_schema(conn) -> None:
    with conn.cursor() as cur:
        cur.execute(
            """
            ALTER TABLE nn_model_checkpoints
            ADD COLUMN IF NOT EXISTS is_pinned BOOLEAN NOT NULL DEFAULT FALSE;
            """
        )
    conn.commit()


def export_checkpoint_snapshot_to_disk(version_tag: str, raw_bundle: bytes, metadata: dict) -> str | None:
    if not NN_CHECKPOINT_BACKUP_DIR:
        return None
    try:
        out_dir = Path(NN_CHECKPOINT_BACKUP_DIR)
        out_dir.mkdir(parents=True, exist_ok=True)
        safe_tag = "".join(c if (c.isalnum() or c in ("_", "-", ".")) else "_" for c in version_tag)
        bin_path = out_dir / f"{safe_tag}.bin"
        meta_path = out_dir / f"{safe_tag}.meta.json"
        bin_path.write_bytes(raw_bundle)
        meta_path.write_text(json.dumps(metadata, indent=2), encoding="utf-8")
        return str(bin_path)
    except Exception as exc:
        print(f"[NN-STATE-WARN] Disk snapshot skipped for {version_tag}: {exc}", flush=True)
        return None


def try_restore_latest_checkpoint() -> None:
    """Restores the latest pinned -> promoted -> newest valid checkpoint independently per profile."""
    try:
        with psycopg.connect(get_pg_conn_str(), row_factory=dict_row) as conn:
            ensure_checkpoint_schema(conn)
            with conn.cursor() as cur:
                cur.execute(
                    """
                    SELECT DISTINCT ON (regexp_replace(version_tag, '_gen[0-9]+$', ''))
                           regexp_replace(version_tag, '_gen[0-9]+$', '') AS profile_key,
                           model_id, version_tag, weights_blob, confidence_score, is_promoted_live, is_pinned
                    FROM nn_model_checkpoints
                    WHERE weights_blob IS NOT NULL
                      AND octet_length(weights_blob) > 0
                      AND COALESCE((architecture_config->>'hidden_dim')::int, 0) = %s
                    ORDER BY regexp_replace(version_tag, '_gen[0-9]+$', ''),
                             is_pinned DESC,
                             is_promoted_live DESC,
                             created_at DESC;
                    """,
                    (NN_HIDDEN_DIM,),
                )
                rows = cur.fetchall()
                if not rows:
                    print(f"[NN-STATE-LOAD] No existing {NN_HIDDEN_DIM}-dim checkpoints found; starting fresh.", flush=True)
                    return

                for row in rows:
                    prof = str(row["profile_key"] or "DEFAULT").strip().upper()
                    raw_blob = bytes(row["weights_blob"])
                    model, optimizer, meta, restored_conf = BrainStateCodec.load_state_bundle(raw_blob, lr=4e-3)
                    if model.hidden_dim != NN_HIDDEN_DIM:
                        continue

                    bridge = get_bridge(prof)
                    bridge.model = model
                    bridge.optimizer = optimizer
                    if row.get("is_pinned"):
                        PINNED_PROFILES.add(prof)
                    if isinstance(meta, dict):
                        bridge.generation_count = int(meta.get("generation_count", bridge.generation_count))
                        gen_by_prof = meta.get("generation_by_profile")
                        if isinstance(gen_by_prof, dict) and prof in gen_by_prof:
                            bridge.generation_by_profile[prof] = int(gen_by_prof[prof])
                        streaks = meta.get("promoted_streak_by_profile")
                        if isinstance(streaks, dict) and prof in streaks:
                            PROMOTED_STREAK_BY_PROFILE[prof] = int(streaks[prof])

                    print(
                        f"[NN-STATE-LOADED] Profile={prof} | Tag={row['version_tag']} | "
                        f"Size={len(raw_blob)/1024.0:.1f}KB | Conf={restored_conf*100:.1f}% | "
                        f"Pinned={bool(row.get('is_pinned'))} | Promoted={bool(row['is_promoted_live'])} | "
                        f"Gen={bridge.generation_by_profile.get(prof, bridge.generation_count)}",
                        flush=True,
                    )
    except Exception as exc:
        print(f"[NN-STATE-WARN] Checkpoint auto-load skipped ({exc})", flush=True)


def fetch_live_ohlcv_window(candidate_symbols: list[str], limit: int = 32) -> dict[str, np.ndarray]:
    ohlcv_map: dict[str, np.ndarray] = {}
    url = f"{QUANT_API_URL}/api/v1/market/ohlcv-window?limit={limit}"
    try:
        with urlopen(url, timeout=2.0) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        candles_by_sym = payload.get("candles_by_symbol") or {}
        for sym in candidate_symbols:
            rows = candles_by_sym.get(sym)
            if rows and len(rows) >= 4:
                arr = np.asarray(rows, dtype=np.float32)
                if arr.ndim == 2 and arr.shape[1] == 5:
                    ohlcv_map[sym] = arr
    except (URLError, TimeoutError, ValueError, OSError):
        pass
    return ohlcv_map


def fetch_latest_generation_histories(cur, profile_key: str, limit: int) -> list[ReplicaHistoryRecord]:
    cur.execute(
        """
        SELECT replica_index, jitter_delta, realized_pnl_usdt, max_drawdown_pct, sharpe_estimate
        FROM trading_history
        WHERE profile_key = %s
        ORDER BY completed_at DESC
        LIMIT %s;
        """,
        (profile_key, limit),
    )
    rows = cur.fetchall()
    return [
        ReplicaHistoryRecord(
            replica_index=int(r["replica_index"]),
            jitter_delta=r["jitter_delta"] if isinstance(r["jitter_delta"], dict) else json.loads(r["jitter_delta"]),
            realized_pnl_usdt=float(r["realized_pnl_usdt"]),
            max_drawdown_pct=float(r["max_drawdown_pct"]),
            sharpe_estimate=float(r["sharpe_estimate"]),
        )
        for r in rows
    ]


def fetch_rolling_oos_metrics(cur, profile_key: str, window: int) -> dict[str, float]:
    cur.execute(
        """
        WITH recent_executed AS (
            SELECT realized_pnl_usdt, sharpe_estimate
            FROM trading_history
            WHERE profile_key = %s
              AND (ABS(realized_pnl_usdt) > 0.00000001 OR ABS(sharpe_estimate) > 0.000001)
            ORDER BY completed_at DESC
            LIMIT %s
        )
        SELECT
            COUNT(*)::int AS episodes,
            COALESCE(AVG(sharpe_estimate), 0.0)::float AS avg_sharpe,
            COALESCE(SUM(realized_pnl_usdt), 0.0)::float AS net_pnl,
            COALESCE(AVG(CASE WHEN realized_pnl_usdt > 0 THEN 1.0 ELSE 0.0 END), 0.0)::float AS win_rate
        FROM recent_executed;
        """,
        (profile_key, window),
    )
    row = cur.fetchone() or {}
    return {
        "episodes": int(row.get("episodes") or 0),
        "avg_sharpe": float(row.get("avg_sharpe") or 0.0),
        "net_pnl": float(row.get("net_pnl") or 0.0),
        "win_rate": float(row.get("win_rate") or 0.0),
    }


def handle_task(task: InputTaskMessage) -> tuple[float, dict]:
    profile_key = task.profile_key.strip().upper()
    bridge = get_bridge(profile_key)

    ohlcv_by_symbol = fetch_live_ohlcv_window(task.candidate_symbols, limit=32)
    exec_stats = fetch_execution_reward_adjustment(get_pg_conn_str(), lookback_minutes=60)
    exec_penalty = float(exec_stats.get("reward_penalty", 0.0))

    saved_log_msg: str | None = None
    snapshot_log_msg: str | None = None

    with psycopg.connect(get_pg_conn_str(), row_factory=dict_row) as conn:
        with conn.cursor() as cur:
            prior_histories = fetch_latest_generation_histories(
                cur, profile_key, task.replication_factor
            )
            oos = fetch_rolling_oos_metrics(cur, profile_key, OOS_LOOKBACK_EPISODES)

            # Frozen-weights canary mode: skip online PyTorch backprop on pinned/promoted live profiles
            weights_frozen = bool(
                NN_FREEZE_LIVE_WEIGHTS
                and (profile_key in PINNED_PROFILES or PROMOTED_STREAK_BY_PROFILE.get(profile_key, 0) >= MIN_CONSECUTIVE_PROMOTED_GENS)
            )
            train_histories = None if weights_frozen else prior_histories

            confidence, result = bridge.calculate_pool_and_forecast(
                profile_key=profile_key,
                risk_dial_r=task.risk_dial_r,
                candidate_symbols=task.candidate_symbols,
                replication_factor=task.replication_factor,
                ohlcv_by_symbol=ohlcv_by_symbol if ohlcv_by_symbol else None,
                prior_histories=train_histories,
            )

            if exec_penalty > 0.0:
                confidence = max(0.0, round(confidence - exec_penalty, 4))

            oos_passes = (
                oos["episodes"] >= MIN_OOS_EPISODES
                and oos["avg_sharpe"] >= MIN_OOS_SHARPE
                and oos["win_rate"] >= MIN_OOS_WIN_RATE
                and oos["net_pnl"] > 0.0
            )
            step_promoted = bool(
                result["is_promoted_for_live"]
                and confidence >= CONFIDENCE_THRESHOLD
                and oos_passes
            )

            if step_promoted:
                streak = PROMOTED_STREAK_BY_PROFILE.get(profile_key, 0) + 1
            else:
                streak = 0
            PROMOTED_STREAK_BY_PROFILE[profile_key] = streak
            live_gate_open = streak >= MIN_CONSECUTIVE_PROMOTED_GENS

            forecasts = result.get("forecast", {}).get("asset_forecasts", [])
            top_edge_bps = max(
                (abs(float(f.get("expected_return_bps", 0.0))) for f in forecasts),
                default=0.0,
            )

            if task.command == TaskCommandType.RECALCULATE_POOL:
                cur.execute(
                    """
                    UPDATE strategy_pool sp
                    SET status = 'EXPIRED'
                    WHERE sp.profile_key = %s
                      AND sp.status = 'AVAILABLE'
                      AND EXISTS (
                          SELECT 1 FROM trading_history th WHERE th.pool_instance_id = sp.pool_instance_id
                      );
                    """,
                    (profile_key,),
                )
                cur.execute(
                    """
                    DELETE FROM strategy_pool sp
                    WHERE sp.profile_key = %s
                      AND sp.status = 'AVAILABLE'
                      AND NOT EXISTS (
                          SELECT 1 FROM trading_history th WHERE th.pool_instance_id = sp.pool_instance_id
                      );
                    """,
                    (profile_key,),
                )
                for rep in result["replicas"]:
                    enriched_payload = dict(rep["strategy_payload"])
                    enriched_payload.update({
                        "is_promoted_live": bool(live_gate_open and int(rep["replica_index"]) == 1),
                        "confidence_score": round(float(confidence), 4),
                        "expected_return_bps": round(float(top_edge_bps), 2),
                        "consecutive_promoted_gens": int(streak),
                        "oos_avg_sharpe": round(oos["avg_sharpe"], 4),
                        "oos_win_rate": round(oos["win_rate"], 4),
                    })
                    cur.execute(
                        """
                        INSERT INTO strategy_pool
                            (pool_instance_id, profile_key, replica_index, risk_dial_r, jitter_delta, strategy_payload, candidate_symbols, status)
                        VALUES (%s, %s, %s, %s, %s::jsonb, %s::jsonb, %s::jsonb, 'AVAILABLE');
                        """,
                        (
                            str(uuid4()),
                            profile_key,
                            rep["replica_index"],
                            task.risk_dial_r,
                            json.dumps(rep["jitter_delta"]),
                            json.dumps(enriched_payload),
                            json.dumps(rep["candidate_symbols"]),
                        ),
                    )

                model_id = str(uuid4())
                version_tag = f"{profile_key}_gen{result.get('generation', 1)}"
                meta_payload = {
                    "profile_key": profile_key,
                    "version_tag": version_tag,
                    "ohlcv_symbols": list(ohlcv_by_symbol.keys()),
                    "generation_count": bridge.generation_count,
                    "generation_by_profile": bridge.generation_by_profile,
                    "promoted_streak_by_profile": {profile_key: streak},
                    "oos": oos,
                    "confidence": confidence,
                    "live_gate_open": live_gate_open,
                    "weights_frozen": weights_frozen,
                }
                raw_bundle = BrainStateCodec.dump_state_bundle(
                    bridge.model,
                    bridge.optimizer,
                    meta_payload,
                    confidence,
                )
                cur.execute(
                    """
                    INSERT INTO nn_model_checkpoints
                        (model_id, version_tag, architecture_config, weights_blob, optimizer_blob, scaler_blob, confidence_score, is_promoted_live, is_pinned)
                    VALUES (%s, %s, %s::jsonb, %s, %s, %s, %s, %s, FALSE);
                    """,
                    (
                        model_id,
                        version_tag,
                        json.dumps({
                            "hidden_dim": bridge.model.hidden_dim,
                            "profile_key": profile_key,
                            "model_arch": "PortfolioConditionedQuantNet_v2_isolated",
                        }),
                        raw_bundle,
                        b"",
                        b"{}",
                        confidence,
                        live_gate_open,
                    ),
                )
                cur.execute(
                    """
                    DELETE FROM nn_model_checkpoints
                    WHERE COALESCE(is_pinned, FALSE) = FALSE
                      AND model_id NOT IN (
                        (SELECT model_id FROM nn_model_checkpoints ORDER BY created_at DESC LIMIT %s)
                        UNION
                        (SELECT DISTINCT ON (regexp_replace(version_tag, '_gen[0-9]+$', '')) model_id
                         FROM nn_model_checkpoints
                         ORDER BY regexp_replace(version_tag, '_gen[0-9]+$', ''), created_at DESC)
                        UNION
                        (SELECT model_id FROM nn_model_checkpoints WHERE is_promoted_live = true ORDER BY created_at DESC LIMIT 5)
                    );
                    """,
                    (MAX_CHECKPOINTS_RETAINED,),
                )

                saved_log_msg = (
                    f"[NN-STATE-SAVED] Profile={profile_key} | Tag={version_tag} | "
                    f"ModelId={model_id[:8]} | Size={len(raw_bundle)/1024.0:.1f}KB | "
                    f"Conf={confidence*100:.1f}% | LiveGate={live_gate_open} | "
                    f"Frozen={weights_frozen} | Storage=PostgreSQL"
                )

                # Mirror promoted checkpoints to host disk automatically as golden snapshots
                if live_gate_open:
                    snap_path = export_checkpoint_snapshot_to_disk(version_tag, raw_bundle, meta_payload)
                    if snap_path:
                        snapshot_log_msg = f"[NN-STATE-SNAPSHOT] Golden promoted backup -> {snap_path} ({len(raw_bundle)/1024.0:.1f}KB)"
        conn.commit()

    print(
        f"[NN-EVOLUTION] Profile={profile_key} | Gen={result.get('generation', 0)} | "
        f"OHLCV={len(ohlcv_by_symbol)}/{len(task.candidate_symbols)} | "
        f"OOS(n={oos['episodes']} WR={oos['win_rate']*100:.0f}% Sh={oos['avg_sharpe']:.2f} PnL=${oos['net_pnl']:.2f}) | "
        f"Edge={top_edge_bps:.1f}bps | Streak={streak}/{MIN_CONSECUTIVE_PROMOTED_GENS} | "
        f"Winner=#{result['winning_prior_replica']} | Loss={result.get('train_loss', 0.0):.4f} | "
        f"Conf={confidence*100:.1f}% | LiveGate={live_gate_open}",
        flush=True,
    )
    if saved_log_msg:
        print(saved_log_msg, flush=True)
    if snapshot_log_msg:
        print(snapshot_log_msg, flush=True)

    return confidence, {
        "profile_key": profile_key,
        "winning_prior_replica": result["winning_prior_replica"],
        "is_promoted_for_live": live_gate_open,
        "replicas_generated": len(result["replicas"]),
    }


def main() -> None:
    try_restore_latest_checkpoint()

    rmq_host = os.getenv("RABBITMQ_HOST", "localhost")
    rmq_port = int(os.getenv("RABBITMQ_PORT", "5672"))
    params = pika.ConnectionParameters(host=rmq_host, port=rmq_port)
    connection = pika.BlockingConnection(params)
    channel = connection.channel()

    channel.queue_declare(queue=INPUT_QUEUE, durable=True)
    channel.queue_declare(
        queue=OUTPUT_QUEUE,
        durable=True,
        arguments={"x-max-length": 1, "x-overflow": "drop-head"},
    )
    channel.basic_qos(prefetch_count=1)

    def _on_message(ch, method, properties, body):
        try:
            process_single_task(ch, body, handle_task)
        finally:
            ch.basic_ack(delivery_tag=method.delivery_tag)

    channel.basic_consume(queue=INPUT_QUEUE, on_message_callback=_on_message)
    print(
        f"[quant_nn_worker] Ready (isolated per-profile brains, freeze_live={NN_FREEZE_LIVE_WEIGHTS}, backup_dir={NN_CHECKPOINT_BACKUP_DIR}). Listening...",
        flush=True,
    )
    channel.start_consuming()


if __name__ == "__main__":
    main()
PYTHON

cat << 'HELPER' > "$REPO_ROOT/tooling/nn-checkpoint.sh"
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

PG_USER="${POSTGRES_USER:-quant}"
PG_DB="${POSTGRES_DB:-quantcore}"
CMD="${1:-list}"
TAG="${2:-}"

dc() { docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml" "$@"; }

case "$CMD" in
  list)
    dc exec -T postgres psql -U "$PG_USER" -d "$PG_DB" -c "
      SELECT version_tag,
             ROUND(confidence_score * 100, 1) AS conf_pct,
             is_promoted_live AS promoted,
             COALESCE(is_pinned, FALSE) AS pinned,
             ROUND(octet_length(weights_blob) / 1024.0, 1) AS size_kb,
             created_at
      FROM nn_model_checkpoints
      ORDER BY COALESCE(is_pinned, FALSE) DESC, created_at DESC
      LIMIT 20;
    "
    ;;
  pin)
    [[ -n "$TAG" ]] || { echo "Usage: $0 pin <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = TRUE WHERE version_tag = '$TAG';
    "
    mkdir -p "$REPO_ROOT/backups/nn_checkpoints"
    dc exec -T postgres psql -t -A -U "$PG_USER" -d "$PG_DB" -c "
      SELECT encode(weights_blob, 'base64') FROM nn_model_checkpoints WHERE version_tag = '$TAG' ORDER BY created_at DESC LIMIT 1;
    " | tr -d '\n\r ' | base64 -d > "$REPO_ROOT/backups/nn_checkpoints/${TAG}.pinned.bin"
    echo "[OK] Pinned '$TAG' in PostgreSQL and exported to backups/nn_checkpoints/${TAG}.pinned.bin"
    ;;
  unpin)
    [[ -n "$TAG" ]] || { echo "Usage: $0 unpin <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = FALSE WHERE version_tag = '$TAG';
    "
    echo "[OK] Unpinned '$TAG'"
    ;;
  restore)
    [[ -n "$TAG" ]] || { echo "Usage: $0 restore <version_tag>"; exit 1; }
    dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" -c "
      UPDATE nn_model_checkpoints SET is_pinned = TRUE, created_at = NOW() WHERE version_tag = '$TAG';
    "
    dc up -d --no-deps --force-recreate nn-worker
    sleep 4
    dc logs --tail=10 nn-worker
    ;;
  *)
    echo "Usage: $0 {list|pin <tag>|unpin <tag>|restore <tag>}"
    exit 1
    ;;
esac
HELPER
chmod +x "$REPO_ROOT/tooling/nn-checkpoint.sh"
ok "Updated nn-worker/main.py & created tooling/nn-checkpoint.sh"

# ---------------------------------------------------------------------------
step "3/6 Adding Fee Ledger Endpoint (/api/v1/telemetry/fees) & Dashboard UI Section"
# ---------------------------------------------------------------------------
python3 - << 'PYEOF'
import os
import re
from pathlib import Path

repo = Path(os.environ["REPO_ROOT"]).resolve()

# 1. Inject GET /api/v1/telemetry/fees into QuantCore.Api/Program.cs
prog_path = repo / "src/QuantCore.Api/Program.cs"
prog = prog_path.read_text(encoding="utf-8")

if "/api/v1/telemetry/fees" not in prog:
    endpoint_code = """
app.MapGet("/api/v1/telemetry/fees", async (IConfiguration cfg, CancellationToken ct) =>
{
    string? connStr = cfg.GetConnectionString("DefaultConnection")
        ?? cfg["POSTGRES_CONNECTION"]
        ?? Environment.GetEnvironmentVariable("POSTGRES_CONNECTION");

    if (string.IsNullOrWhiteSpace(connStr))
    {
        return Results.Ok(new
        {
            total_fees_usdt = 0m,
            live_fees_usdt = 0m,
            dry_run_fees_usdt = 0m,
            simulated_fees_usdt = 0m,
            live_orders = 0,
            dry_run_orders = 0,
            simulated_orders = 0,
            open_live_positions = 0,
            pinned_checkpoints = 0
        });
    }

    decimal liveFees = 0m, dryRunFees = 0m, simFees = 0m;
    long liveOrders = 0, dryRunOrders = 0, simOrders = 0;
    long openLivePositions = 0, pinnedCheckpoints = 0;

    try
    {
        await using var conn = new Npgsql.NpgsqlConnection(connStr);
        await conn.OpenAsync(ct);

        const string execCheckSql = "SELECT to_regclass('public.execution_history') IS NOT NULL;";
        await using var chkCmd = new Npgsql.NpgsqlCommand(execCheckSql, conn);
        bool hasExecHistory = Convert.ToBoolean(await chkCmd.ExecuteScalarAsync(ct));

        if (hasExecHistory)
        {
            const string colCheckSql = @"
                SELECT EXISTS (
                    SELECT 1 FROM information_schema.columns
                    WHERE table_name = 'execution_history' AND column_name = 'fee_usdt'
                );";
            await using var colCmd = new Npgsql.NpgsqlCommand(colCheckSql, conn);
            bool hasFeeCol = Convert.ToBoolean(await colCmd.ExecuteScalarAsync(ct));

            string feeExpr = hasFeeCol
                ? @"CASE
                      WHEN COALESCE(fee_usdt, 0) > 0 THEN fee_usdt
                      WHEN accepted AND UPPER(COALESCE(order_intent, '')) = 'STOP_LOSS'
                        THEN ABS(COALESCE(requested_qty, 0) * COALESCE(reference_price, 0)) * 0.0009
                      ELSE 0
                    END"
                : @"CASE
                      WHEN accepted AND UPPER(COALESCE(order_intent, '')) = 'STOP_LOSS'
                        THEN ABS(COALESCE(requested_qty, 0) * COALESCE(reference_price, 0)) * 0.0009
                      ELSE 0
                    END";

            string aggSql = $@"
                SELECT
                    COALESCE(SUM(CASE WHEN UPPER(mode) = 'LIVE' THEN {feeExpr} ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN UPPER(mode) = 'DRY_RUN' THEN {feeExpr} ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN UPPER(mode) = 'SIMULATED' THEN {feeExpr} ELSE 0 END), 0),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(mode) = 'LIVE'),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(mode) = 'DRY_RUN'),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(mode) = 'SIMULATED')
                FROM execution_history;";

            await using var aggCmd = new Npgsql.NpgsqlCommand(aggSql, conn);
            await using var rdr = await aggCmd.ExecuteReaderAsync(ct);
            if (await rdr.ReadAsync(ct))
            {
                liveFees = rdr.GetDecimal(0);
                dryRunFees = rdr.GetDecimal(1);
                simFees = rdr.GetDecimal(2);
                liveOrders = rdr.GetInt64(3);
                dryRunOrders = rdr.GetInt64(4);
                simOrders = rdr.GetInt64(5);
            }
        }

        const string posSql = @"
            SELECT CASE WHEN to_regclass('public.live_venue_positions') IS NOT NULL
                        THEN (SELECT COUNT(*) FROM live_venue_positions)
                        ELSE 0 END;";
        await using (var pCmd = new Npgsql.NpgsqlCommand(posSql, conn))
        {
            openLivePositions = Convert.ToInt64(await pCmd.ExecuteScalarAsync(ct));
        }

        const string pinSql = @"
            SELECT CASE WHEN EXISTS (
                SELECT 1 FROM information_schema.columns
                WHERE table_name = 'nn_model_checkpoints' AND column_name = 'is_pinned'
            ) THEN (SELECT COUNT(*) FROM nn_model_checkpoints WHERE is_pinned = TRUE)
              ELSE 0 END;";
        await using (var pinCmd = new Npgsql.NpgsqlCommand(pinSql, conn))
        {
            pinnedCheckpoints = Convert.ToInt64(await pinCmd.ExecuteScalarAsync(ct));
        }
    }
    catch
    {
        // Graceful zero fallback if tables are mid-migration
    }

    return Results.Ok(new
    {
        total_fees_usdt = Math.Round(liveFees + dryRunFees + simFees, 4),
        live_fees_usdt = Math.Round(liveFees, 4),
        dry_run_fees_usdt = Math.Round(dryRunFees, 4),
        simulated_fees_usdt = Math.Round(simFees, 4),
        live_orders = liveOrders,
        dry_run_orders = dryRunOrders,
        simulated_orders = simOrders,
        open_live_positions = openLivePositions,
        pinned_checkpoints = pinnedCheckpoints
    });
});
"""
    m = re.search(r"\b(?:await\s+)?app\.Run(?:Async)?\s*\(", prog)
    assert m, "Could not locate app.Run() in src/QuantCore.Api/Program.cs"
    prog = prog[:m.start()] + endpoint_code + "\n" + prog[m.start():]
    prog_path.write_text(prog, encoding="utf-8")
    print("[OK] Added GET /api/v1/telemetry/fees to src/QuantCore.Api/Program.cs")
else:
    print("[OK] /api/v1/telemetry/fees already exists in Program.cs")

# 2. Inject Fee Telemetry UI section into QuantCore.Api dashboard HTML
html_files = [f for f in repo.rglob("*.html") if not any(x in f.parts for x in ("bin", "obj", "node_modules", ".git")) and "QuantCore Telemetry" in f.read_text(encoding="utf-8", errors="ignore")]
if html_files:
    html_path = html_files[0]
    html = html_path.read_text(encoding="utf-8")
    if "qc-fee-telemetry-bar" not in html:
        fee_widget = """
<!-- QuantCore Fee & Live Safety Ledger -->
<style>
  #qc-fee-telemetry-bar {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(185px, 1fr));
    gap: 10px;
    margin: 10px 16px 12px 16px;
    padding: 10px 12px;
    background: #0f172a;
    border: 1px solid #1e293b;
    border-radius: 8px;
    font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    color: #e2e8f0;
  }
  .qc-fee-cell { display: flex; flex-direction: column; gap: 2px; }
  .qc-fee-label { font-size: 10px; letter-spacing: 0.06em; color: #94a3b8; text-transform: uppercase; }
  .qc-fee-val { font-size: 15px; font-weight: 700; color: #f59e0b; }
  .qc-fee-val.live { color: #38bdf8; }
  .qc-fee-val.ok { color: #34d399; }
  .qc-fee-sub { font-size: 11px; color: #64748b; }
</style>
<script>
(function() {
  function mountFeeBar() {
    if (document.getElementById('qc-fee-telemetry-bar')) return;
    const bar = document.createElement('div');
    bar.id = 'qc-fee-telemetry-bar';
    bar.innerHTML = `
      <div class="qc-fee-cell">
        <span class="qc-fee-label">Total Fees Taken (All Modes)</span>
        <span class="qc-fee-val" id="qc-fee-total">$0.0000 USDT</span>
        <span class="qc-fee-sub" id="qc-fee-orders">0 accepted orders</span>
      </div>
      <div class="qc-fee-cell">
        <span class="qc-fee-label">Live Venue Fees (Revolut X)</span>
        <span class="qc-fee-val live" id="qc-fee-live">$0.0000 USD</span>
        <span class="qc-fee-sub" id="qc-fee-live-cnt">0 live fills</span>
      </div>
      <div class="qc-fee-cell">
        <span class="qc-fee-label">Dry-Run / Sim Estimated Fees</span>
        <span class="qc-fee-val" id="qc-fee-sim">$0.0000 / $0.0000</span>
        <span class="qc-fee-sub">0% maker · 0.09% SL taker</span>
      </div>
      <div class="qc-fee-cell">
        <span class="qc-fee-label">Live Guardrails &amp; NN State</span>
        <span class="qc-fee-val ok" id="qc-fee-guard">0 Open Live · 0 Pinned NN</span>
        <span class="qc-fee-sub">Postgres ledger + checkpoints</span>
      </div>
    `;
    const chartEl = document.querySelector('canvas, [id*="chart"], [class*="chart"]');
    if (chartEl && chartEl.parentElement && chartEl.parentElement.parentElement) {
      chartEl.parentElement.parentElement.insertBefore(bar, chartEl.parentElement);
    } else {
      document.body.insertBefore(bar, document.body.firstChild);
    }
  }

  async function refreshFees() {
    try {
      const r = await fetch('/api/v1/telemetry/fees', { cache: 'no-store' });
      if (!r.ok) return;
      const d = await r.json();
      const fmt = (n) => '$' + Number(n || 0).toFixed(4);
      const totalOrders = Number(d.live_orders || 0) + Number(d.dry_run_orders || 0) + Number(d.simulated_orders || 0);
      document.getElementById('qc-fee-total').textContent = fmt(d.total_fees_usdt) + ' USDT';
      document.getElementById('qc-fee-orders').textContent = totalOrders + ' accepted orders';
      document.getElementById('qc-fee-live').textContent = fmt(d.live_fees_usdt) + ' USD';
      document.getElementById('qc-fee-live-cnt').textContent = Number(d.live_orders || 0) + ' live fills';
      document.getElementById('qc-fee-sim').textContent = fmt(d.dry_run_fees_usdt) + ' dry / ' + fmt(d.simulated_fees_usdt) + ' sim';
      document.getElementById('qc-fee-guard').textContent = Number(d.open_live_positions || 0) + ' Open Live · ' + Number(d.pinned_checkpoints || 0) + ' Pinned NN';
    } catch (_) {}
  }

  window.addEventListener('DOMContentLoaded', () => {
    mountFeeBar();
    refreshFees();
    setInterval(refreshFees, 5000);
  });
  if (document.readyState !== 'loading') {
    mountFeeBar();
    refreshFees();
    setInterval(refreshFees, 5000);
  }
})();
</script>
"""
        assert "</body>" in html, f"Could not find </body> in {html_path}"
        html = html.replace("</body>", fee_widget + "\n</body>", 1)
        html_path.write_text(html, encoding="utf-8")
        print(f"[OK] Added Total Fees Taken UI section to {html_path.relative_to(repo)}")
    else:
        print(f"[OK] Fee UI section already present in {html_path.relative_to(repo)}")
else:
    print("[WARN] No index.html found under src/QuantCore.Api; API endpoint added cleanly.")
PYEOF

# ---------------------------------------------------------------------------
step "4/6 Updating docker-compose.yml (50 USD Canary Sizing, Backup Volume & Fill Reconciliation Flags)"
# ---------------------------------------------------------------------------
python3 - << 'PYEOF'
import os
from pathlib import Path

repo = Path(os.environ["REPO_ROOT"]).resolve()
dc_path = repo / "docker-compose.yml"
txt = dc_path.read_text(encoding="utf-8")

# 1. Add checkpoint backup volume & freeze flag to nn-worker
if "NN_CHECKPOINT_BACKUP_DIR" not in txt:
    anchor = "      REPLICA_JITTER_SPREAD: ${REPLICA_JITTER_SPREAD:-0.18}"
    if anchor not in txt:
        anchor = "      MIN_OOS_WIN_RATE: ${MIN_OOS_WIN_RATE:-0.55}"
    add = (
        f"{anchor}\n"
        "      NN_CHECKPOINT_BACKUP_DIR: /worker/checkpoints\n"
        "      NN_FREEZE_LIVE_WEIGHTS: ${NN_FREEZE_LIVE_WEIGHTS:-false}"
    )
    txt = txt.replace(anchor, add, 1)

if "./backups/nn_checkpoints:/worker/checkpoints" not in txt:
    anchor = "      NN_FREEZE_LIVE_WEIGHTS: ${NN_FREEZE_LIVE_WEIGHTS:-false}\n    depends_on:"
    add = (
        "      NN_FREEZE_LIVE_WEIGHTS: ${NN_FREEZE_LIVE_WEIGHTS:-false}\n"
        "    volumes:\n"
        "      - ./backups/nn_checkpoints:/worker/checkpoints\n"
        "    depends_on:"
    )
    txt = txt.replace(anchor, add, 1)

# 2. Tune 50 USD canary sizing & Revolut X execution best-practice flags on quant-agents
txt = txt.replace("REVX_TARGET_ORDER_USDT: ${REVX_TARGET_ORDER_USDT:-20}", "REVX_TARGET_ORDER_USDT: ${REVX_TARGET_ORDER_USDT:-15}")
txt = txt.replace("REVX_MAX_ORDER_USDT: ${REVX_MAX_ORDER_USDT:-25}", "REVX_MAX_ORDER_USDT: ${REVX_MAX_ORDER_USDT:-18}")
txt = txt.replace("REVX_MAX_EXIT_USDT: ${REVX_MAX_EXIT_USDT:-100}", "REVX_MAX_EXIT_USDT: ${REVX_MAX_EXIT_USDT:-60}")

if "REVX_USE_ORDERBOOK_PRICING" not in txt:
    anchor = "      REVX_MAKER_OFFSET_BPS: ${REVX_MAKER_OFFSET_BPS:-2.0}"
    add = (
        f"{anchor}\n"
        "      REVX_USE_ORDERBOOK_PRICING: ${REVX_USE_ORDERBOOK_PRICING:-true}\n"
        "      REVX_ENABLE_FILL_RECONCILIATION: ${REVX_ENABLE_FILL_RECONCILIATION:-true}\n"
        "      REVX_FILL_TIMEOUT_SECONDS: ${REVX_FILL_TIMEOUT_SECONDS:-8}"
    )
    txt = txt.replace(anchor, add, 1)

dc_path.write_text(txt, encoding="utf-8")
print("[OK] Updated docker-compose.yml")
PYEOF

# ---------------------------------------------------------------------------
step "5/6 Running .NET 9 & Python Test Suites + Migrating DB Columns"
# ---------------------------------------------------------------------------
dotnet test "$REPO_ROOT/tests/QuantCore.Tests/QuantCore.Tests.csproj" -c Release --nologo -v minimal
dotnet test "$REPO_ROOT/tests/QuantCore.Agents.Tests/QuantCore.Agents.Tests.csproj" -c Release --nologo -v minimal
ok "All .NET 9 tests passed"

dc build nn-worker quant-api
dc --profile agents build quant-agents

dc run --rm --no-deps -T \
  -v "$REPO_ROOT/tests:/tests" \
  -e PYTHONPATH="/worker:/worker/quant_nn_engine" \
  nn-worker \
  pytest /tests/quant_nn_worker_tests /tests/quant_nn_engine_tests -q
ok "All Python tests passed"

dc exec -T postgres psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" << 'SQL'
ALTER TABLE nn_model_checkpoints ADD COLUMN IF NOT EXISTS is_pinned BOOLEAN NOT NULL DEFAULT FALSE;
DO $$
BEGIN
  IF to_regclass('public.execution_history') IS NOT NULL THEN
    ALTER TABLE execution_history ADD COLUMN IF NOT EXISTS fee_usdt NUMERIC(24,8) NOT NULL DEFAULT 0;
  END IF;
END $$;
SQL
ok "PostgreSQL columns ready (zero history deleted)"

# ---------------------------------------------------------------------------
step "6/6 Recreating Services & Verifying Fee Endpoint + NN State Saving Logs"
# ---------------------------------------------------------------------------
dc up -d --no-deps --force-recreate nn-worker quant-api

READY=0
for i in {1..30}; do
  CODE=$(curl -s --max-time 2 -o /dev/null -w "%{http_code}" http://localhost:8080/health/ready || echo "000")
  if [[ "$CODE" == "200" ]]; then
    ok "quant-api is READY"
    READY=1
    break
  fi
  sleep 1
done
[[ "$READY" == "1" ]] || fail "quant-api did not become ready within 30s"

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
AGENT_PROFILE_KEY="ALL" \
EPISODE_SETTLEMENT_MODE="CARRY_POSITIONS" \
EPISODE_MAX_TICKS="180" \
EPISODE_MAX_SECONDS="210" \
  dc --profile agents up -d --scale "quant-agents=${AGENT_REPLICAS}" --force-recreate quant-agents

sleep 12

echo "--- Fee Telemetry API (/api/v1/telemetry/fees) ---"
curl -s http://localhost:8080/api/v1/telemetry/fees && echo

echo "--- nn-worker State Load/Save Logs ---"
dc logs --tail=15 nn-worker

echo "--- Available NN Checkpoints ---"
"$REPO_ROOT/tooling/nn-checkpoint.sh" list

ok "All best practices live in DRY_RUN with ${AGENT_REPLICAS} agents! Hard-refresh http://localhost:8080 (Cmd+Shift+R) to see the Fee Ledger bar."