using System.Data;
using Npgsql;
using QuantCore.Api.Messaging;
using QuantCore.Api.Repositories;
using QuantCore.Api.Services;
using QuantCore.Contracts.Domain;
using QuantCore.Contracts.Messaging;
using RabbitMQ.Client;
using QuantCore.Api.Endpoints;

var builder = WebApplication.CreateBuilder(args);

string pgConnStr = builder.Configuration["POSTGRES_CONNECTION"]
    ?? "Host=localhost;Port=5432;Database=quantcore;Username=quant;Password=quant_secret";

builder.Services.AddSingleton<Func<IDbConnection>>(_ => () => new NpgsqlConnection(pgConnStr));
builder.Services.AddSingleton<IConnection>(_ =>
{
    var factory = new ConnectionFactory
    {
        HostName = builder.Configuration["RABBITMQ_HOST"] ?? "localhost",
        Port = int.Parse(builder.Configuration["RABBITMQ_PORT"] ?? "5672")
    };
    return factory.CreateConnection();
});

builder.Services.AddSingleton<IRabbitMqQueueService, RabbitMqQueueService>();
builder.Services.AddSingleton<IStrategyPoolRepository, StrategyPoolRepository>();
builder.Services.AddSingleton<IInventoryLockRepository, InventoryLockRepository>();
builder.Services.AddSingleton<MarketStreamGateway>();
builder.Services.AddHostedService<PoolWarmupHostedService>();
builder.Services.AddHostedService<BinanceMarketFeedHostedService>();
builder.Services.AddHostedService<StaleClaimReaperHostedService>();

var app = builder.Build();

app.UseDefaultFiles();
app.UseStaticFiles();
app.UseWebSockets();

app.MapGet("/health/live", () => Results.Ok(new { status = "ALIVE" }));
app.MapGet("/health/ready", async (IStrategyPoolRepository poolRepo, CancellationToken ct) =>
{
    int available = await poolRepo.GetAvailablePoolCountAsync(ct);
    return available > 0
        ? Results.Ok(new { status = "READY", available_pool_slots = available })
        : Results.StatusCode(503);
});

app.MapGet("/metrics", async (IStrategyPoolRepository poolRepo, CancellationToken ct) =>
{
    int slots = await poolRepo.GetAvailablePoolCountAsync(ct);
    return Results.Text($"# HELP quantcore_pool_available_slots Available pre-calculated strategy slots\n# TYPE quantcore_pool_available_slots gauge\nquantcore_pool_available_slots {slots}\n", "text/plain");
});

app.MapPost("/api/v1/tasks", (InputTaskMessage task, IRabbitMqQueueService mq) =>
{
    mq.SubmitTaskToInputQueue(task);
    return Results.Accepted($"/api/v1/tasks/status", new { task.JobId, status = "STARTING" });
});

app.MapGet("/api/v1/tasks/status", (IRabbitMqQueueService mq) =>
{
    var status = mq.PeekOutputQueueStatus();
    return status is not null ? Results.Ok(status) : Results.NotFound(new { message = "OUTPUT_QUEUE_EMPTY" });
});

app.MapPost("/api/v1/pool/checkout", async (PoolCheckoutRequest req, IStrategyPoolRepository repo, MarketStreamGateway stream, CancellationToken ct) =>
{
    var slot = await repo.CheckoutNextAvailableSlotAsync(req.AgentId, req.profile_key_normalized(), ct);
    if (slot is null)
    {
        return Results.Conflict(new { error = "POOL_EXHAUSTED_FOR_PROFILE", req.ProfileKey });
    }
    stream.PublishFrame(new LiveStreamFrame("AGENT_CHECKOUT", slot.ProfileKey, slot.RiskDialR, req.AgentId, $"REPLICA_{slot.ReplicaIndex}", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
    return Results.Ok(slot);
});

app.MapPost("/api/v1/inventory/claim-slice", async (ShareSliceClaimRequest req, IInventoryLockRepository repo, MarketStreamGateway stream, IConfiguration cfg, CancellationToken ct) =>
{
    int ttl = cfg.GetValue<int>("LOCK_TTL_SECONDS", 5);
    var res = await repo.ClaimSymbolSliceAtomicAsync(req, ttl, ct);
    if (!res.Claimed)
    {
        return Results.Conflict(res);
    }
    stream.PublishFrame(new LiveStreamFrame("AGENT_SLICE_LOCK", req.Symbol, res.ReservedQuantity, req.AgentId, req.DirectionalBias, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
    return Results.Ok(res);
});

app.Map("/api/v1/stream/live", async (HttpContext ctx, MarketStreamGateway stream, CancellationToken ct) =>
{
    if (!ctx.WebSockets.IsWebSocketRequest)
    {
        ctx.Response.StatusCode = 400;
        return;
    }
    using var ws = await ctx.WebSockets.AcceptWebSocketAsync();
    await stream.HandleDashboardClientAsync(ws, ct);
});

app.MapAgentEpisodeEndpoints();


app.MapGet("/api/v1/telemetry/fees", async (IConfiguration cfg, CancellationToken ct) =>
{
    string? connStr = cfg.GetConnectionString("DefaultConnection")
        ?? cfg["POSTGRES_CONNECTION_STRING"]
        ?? cfg["POSTGRES_CONNECTION"]
        ?? Environment.GetEnvironmentVariable("POSTGRES_CONNECTION_STRING")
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
            const string aggSql = @"
                SELECT
                    COALESCE(SUM(CASE WHEN accepted AND UPPER(execution_mode) = 'LIVE' THEN COALESCE(fee_usdt, 0) ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN accepted AND UPPER(execution_mode) = 'DRY_RUN' THEN COALESCE(fee_usdt, 0) ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN accepted AND UPPER(execution_mode) = 'SIMULATED' THEN COALESCE(fee_usdt, 0) ELSE 0 END), 0),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(execution_mode) = 'LIVE'),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(execution_mode) = 'DRY_RUN'),
                    COUNT(*) FILTER (WHERE accepted AND UPPER(execution_mode) = 'SIMULATED')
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
        // Graceful fallback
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

app.Run();

internal static class RequestExtensions
{
    public static string profile_key_normalized(this PoolCheckoutRequest req) => req.ProfileKey.Trim().ToUpperInvariant();
}
