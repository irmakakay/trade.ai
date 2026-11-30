using System.Collections.Concurrent;
using System.Globalization;
using System.Text;
using System.Text.Json;
using QuantCore.Agents.Execution.Auth;

namespace QuantCore.Agents.Execution;

public sealed class RevolutXExecutionGateway : IOrderExecutionGateway
{
    private static readonly HttpClient PublicClient = new()
    {
        Timeout = TimeSpan.FromSeconds(2)
    };

    private static readonly ConcurrentDictionary<string, (decimal BaseStep, decimal QuoteStep)> PairStepsCache =
        new(StringComparer.OrdinalIgnoreCase)
        {
            ["BTC-USD"] = (0.00000001m, 0.01m),
            ["ETH-USD"] = (0.00000001m, 0.01m),
            ["SOL-USD"] = (0.000001m, 0.001m),
        };

    private static DateTimeOffset _lastPairsRefreshUtc = DateTimeOffset.MinValue;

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

    private static decimal SnapDown(decimal value, decimal step)
    {
        if (step <= 0m) return value;
        return Math.Floor(value / step) * step;
    }

    private static decimal SnapNearest(decimal value, decimal step)
    {
        if (step <= 0m) return value;
        return Math.Round(value / step, MidpointRounding.AwayFromZero) * step;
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

        if (useOrderBookPricing && (DateTimeOffset.UtcNow - _lastPairsRefreshUtc) > TimeSpan.FromMinutes(15))
        {
            await TryRefreshPairStepsAsync(ct);
        }

        var (baseStep, quoteStep) = PairStepsCache.GetValueOrDefault(
            pair,
            (0.00000001m, refPrice >= 100m ? 0.01m : 0.001m));

        // 1. Live Exchange Balance Check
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
                        execQty = availBase;
                    }
                }
            }
        }

        // Enforce exact exchange base_step precision (e.g. 0.000001 for SOL-USD, 0.00000001 for BTC/ETH)
        execQty = SnapDown(execQty, baseStep);
        if (execQty <= 0m)
        {
            return new ExecutionOrderResult(false, ProviderName, mode, null, $"Quantity rounds below base_step ({baseStep}) for {pair}", 0m, 0m);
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
            // 2. Price off authenticated Revolut X top-of-book (100 req/s tier) when enabled
            decimal offsetFactor = Math.Max(0m, makerOffsetBps) / 10_000m;
            decimal passivePrice = side == "buy"
                ? refPrice * (1m - offsetFactor)
                : refPrice * (1m + offsetFactor);

            if (useOrderBookPricing)
            {
                var book = await TryFetchTopOfBookAsync(pair, ct);
                if (book is not null && book.Value.BestBid > 0m && book.Value.BestAsk > 0m)
                {
                    if (side == "buy")
                    {
                        passivePrice = Math.Min(book.Value.BestBid, book.Value.BestAsk - quoteStep);
                    }
                    else
                    {
                        passivePrice = Math.Max(book.Value.BestAsk, book.Value.BestBid + quoteStep);
                    }
                    _logger.LogInformation(
                        "[RevolutXGateway] Top-of-book priced {Side} {Pair} @ {Price} (RevX Bid={Bid}, Ask={Ask}, Ref={Ref:F4})",
                        side, pair, passivePrice, book.Value.BestBid, book.Value.BestAsk, refPrice);
                }
            }

            // Snap to exact exchange quote_step (0.01 BTC/ETH, 0.001 SOL)
            passivePrice = side == "buy"
                ? SnapDown(passivePrice, quoteStep)
                : SnapNearest(passivePrice, quoteStep);
            if (passivePrice <= 0m) passivePrice = SnapNearest(refPrice, quoteStep);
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

        // 3. Live post_only Fill Reconciliation & Auto-Cancel TTL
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

    private async Task TryRefreshPairStepsAsync(CancellationToken ct)
    {
        try
        {
            HttpResponseMessage resp;
            if (_authenticator.HasCredentials)
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, "/api/1.0/configuration/pairs");
                resp = await _httpClient.SendAsync(req, ct);
            }
            else
            {
                string baseUrl = (_config["REVX_API_BASE_URL"] ?? "https://revx.revolut.com").TrimEnd('/');
                resp = await PublicClient.GetAsync($"{baseUrl}/api/1.0/public/configuration/pairs", ct);
            }

            using (resp)
            {
                if (!resp.IsSuccessStatusCode) return;
                string body = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) return;

                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                    if (prop.Value.TryGetProperty("base_step", out var bsEl) &&
                        prop.Value.TryGetProperty("quote_step", out var qsEl) &&
                        TryParseDecimal(bsEl, out decimal bs) && bs > 0m &&
                        TryParseDecimal(qsEl, out decimal qs) && qs > 0m)
                    {
                        string normalized = prop.Name.Replace('/', '-').ToUpperInvariant();
                        PairStepsCache[normalized] = (bs, qs);
                    }
                }
                _lastPairsRefreshUtc = DateTimeOffset.UtcNow;
            }
        }
        catch
        {
            // Keep hardcoded safe fallbacks
        }
    }

    private async Task<(decimal BestBid, decimal BestAsk)?> TryFetchTopOfBookAsync(string pair, CancellationToken ct)
    {
        // Prefer authenticated /api/1.0/order-book/{pair} (100 req/s tier) to avoid 1 req/s public throttling
        if (_authenticator.HasCredentials)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, $"/api/1.0/order-book/{pair}");
                using var resp = await _httpClient.SendAsync(req, ct);
                if (resp.IsSuccessStatusCode)
                {
                    string body = await resp.Content.ReadAsStringAsync(ct);
                    var parsed = ParseOrderBook(body);
                    if (parsed is not null) return parsed;
                }
            }
            catch
            {
                // Non-fatal fallback
            }
        }

        try
        {
            string baseUrl = (_config["REVX_API_BASE_URL"] ?? "https://revx.revolut.com").TrimEnd('/');
            using var resp = await PublicClient.GetAsync($"{baseUrl}/api/2.0/public/order-book/{pair}", ct);
            if (resp.IsSuccessStatusCode)
            {
                string body = await resp.Content.ReadAsStringAsync(ct);
                return ParseOrderBook(body);
            }
        }
        catch
        {
            // Non-fatal fallback to reference price
        }

        return null;
    }

    private static (decimal BestBid, decimal BestAsk)? ParseOrderBook(string body)
    {
        using var doc = JsonDocument.Parse(body);
        var root = doc.RootElement.TryGetProperty("data", out var dataEl) && dataEl.ValueKind == JsonValueKind.Object
            ? dataEl
            : doc.RootElement;

        decimal bestBid = ExtractTopLevelPrice(root, "bids");
        decimal bestAsk = ExtractTopLevelPrice(root, "asks");
        return (bestBid > 0m && bestAsk > 0m) ? (bestBid, bestAsk) : null;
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
