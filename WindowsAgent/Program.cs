using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using WindowsAgent;

// Ensure 100% physical screen capture & exact cursor mapping regardless of Windows DPI scaling (125%, 150%, etc.)
EnablePerMonitorDpiAwareness();

int port = 8765;
string? customPin = null;
bool allowLan = false;
bool disableSim = false;

for (int i = 0; i < args.Length; i++)
{
    if (args[i] == "--port" && i + 1 < args.Length && int.TryParse(args[i + 1], out int parsedPort))
    {
        port = parsedPort;
    }
    else if (args[i] == "--pin" && i + 1 < args.Length)
    {
        customPin = args[i + 1];
    }
    else if (args[i] == "--allow-lan")
    {
        allowLan = true;
    }
    else if (args[i] == "--no-sim")
    {
        disableSim = true;
    }
}

string pin = string.IsNullOrWhiteSpace(customPin)
    ? RandomNumberGenerator.GetInt32(100000, 999999).ToString()
    : customPin.Trim();
byte[] pinKeyBytes = Encoding.UTF8.GetBytes(pin);

// Brute-force protection: max 5 failed attempts -> 5 minute ban per IP
const int MaxFailedAttempts = 5;
var banDuration = TimeSpan.FromMinutes(5);
var failedAttempts = new ConcurrentDictionary<string, (int Count, DateTimeOffset BannedUntil)>();

var builder = WebApplication.CreateBuilder(args);
builder.WebHost.UseUrls($"http://0.0.0.0:{port}");
builder.Logging.SetMinimumLevel(LogLevel.Warning);

var app = builder.Build();
app.UseWebSockets(new WebSocketOptions
{
    KeepAliveInterval = TimeSpan.FromSeconds(15)
});

var streamer = new ScreenStreamer();

Console.WriteLine("============================================");
Console.WriteLine("       WinRemote Agent (.NET 10)            ");
Console.WriteLine("============================================");
Console.WriteLine($"Port       : {port}");
Console.WriteLine($"Pairing PIN: {pin}");
Console.WriteLine($"Security   : HMAC-SHA256 Challenge-Response + Rate Limit (5 fails / 5 min)");
Console.WriteLine($"Access     : {(allowLan ? "localhost + Tailscale + Wi-Fi LAN (--allow-lan)" : "SECURE MODE — localhost + Tailscale ONLY (Wi-Fi LAN blocked)")}");
Console.WriteLine($"Web /sim   : {(disableSim ? "DISABLED (--no-sim)" : "enabled (trusted IPs only)")}");
Console.WriteLine("Allowed URLs:");
foreach (string ip in GetLocalIPv4Addresses(allowLan))
{
    Console.WriteLine($"  ws://{ip}:{port}/ws");
}
Console.WriteLine("============================================");
Console.WriteLine("Waiting for iPhone client... (Ctrl+C to quit)");

// Security Gate: Block unauthorized Wi-Fi LAN / external IPs before any endpoint executes
app.Use(async (context, next) =>
{
    var remoteIp = context.Connection.RemoteIpAddress;
    if (!IsTrustedClient(remoteIp, allowLan))
    {
        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] BLOCKED untrusted IP: {remoteIp} -> {context.Request.Path}");
        context.Response.StatusCode = StatusCodes.Status403Forbidden;
        return;
    }
    await next();
});

app.MapGet("/", () => Results.Ok(new
{
    name = Environment.MachineName,
    service = "WinRemote",
    port,
    websocket = "/ws",
    security = new
    {
        challengeResponse = "HMAC-SHA256",
        lanAllowed = allowLan,
        tailscaleOnly = !allowLan
    },
    screen = Screen.PrimaryScreen?.Bounds is { } b ? new { width = b.Width, height = b.Height } : null
}));

IResult ServeSimulator()
{
    if (disableSim)
    {
        return Results.NotFound();
    }
    string[] candidates =
    [
        Path.Combine(app.Environment.ContentRootPath, "wwwroot", "simulator.html"),
        Path.Combine(AppContext.BaseDirectory, "wwwroot", "simulator.html")
    ];
    string? path = candidates.FirstOrDefault(File.Exists);
    return path is null
        ? Results.NotFound("simulator.html not found")
        : Results.Content(File.ReadAllText(path), "text/html; charset=utf-8");
}

app.MapGet("/sim", ServeSimulator);
app.MapGet("/simulator", ServeSimulator);

app.Map("/ws", async context =>
{
    if (!context.WebSockets.IsWebSocketRequest)
    {
        context.Response.StatusCode = StatusCodes.Status400BadRequest;
        return;
    }

    string remoteIp = NormalizeIpString(context.Connection.RemoteIpAddress);
    if (IsBanned(remoteIp, out int retrySeconds))
    {
        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] BLOCKED banned IP: {remoteIp} ({retrySeconds}s left)");
        context.Response.StatusCode = StatusCodes.Status429TooManyRequests;
        return;
    }

    using var ws = await context.WebSockets.AcceptWebSocketAsync();
    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client connected: {remoteIp}");

    // Generate unique random 32-byte nonce for this session (prevents replay & eavesdropping)
    byte[] nonceBytes = RandomNumberGenerator.GetBytes(32);
    string nonceHex = Convert.ToHexString(nonceBytes).ToLowerInvariant();
    byte[] expectedProof = HMACSHA256.HashData(pinKeyBytes, Encoding.UTF8.GetBytes(nonceHex));

    bool authenticated = false;
    var authDeadline = DateTimeOffset.UtcNow.AddSeconds(12);
    var sendLock = new SemaphoreSlim(1, 1);
    var streamLock = new SemaphoreSlim(1, 1);
    var frameSignal = new SemaphoreSlim(0, 1);
    bool connectionClosed = false;
    CancellationTokenSource? streamCts = null;
    Task? streamTask = null;

    void WakeStreamer()
    {
        if (frameSignal.CurrentCount == 0)
        {
            try { frameSignal.Release(); } catch (ObjectDisposedException) { } catch (SemaphoreFullException) { }
        }
    }

    async Task SendJsonAsync(object payload, CancellationToken ct)
    {
        if (connectionClosed || ws.State != WebSocketState.Open) return;
        byte[] data = JsonSerializer.SerializeToUtf8Bytes(payload);
        try
        {
            await sendLock.WaitAsync(ct);
            try
            {
                if (!connectionClosed && ws.State == WebSocketState.Open)
                {
                    using var sendTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    sendTimeout.CancelAfter(TimeSpan.FromSeconds(5));
                    await ws.SendAsync(data, WebSocketMessageType.Text, true, sendTimeout.Token);
                }
            }
            finally
            {
                sendLock.Release();
            }
        }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
        catch (WebSocketException) { }
    }

    async Task StopStreamingCoreAsync()
    {
        if (streamCts is not null)
        {
            try { await streamCts.CancelAsync(); } catch { }
            if (streamTask is not null)
            {
                try { await streamTask; } catch { }
            }
            streamCts.Dispose();
            streamCts = null;
            streamTask = null;
        }
    }

    async Task StopStreamingAsync()
    {
        try
        {
            await streamLock.WaitAsync();
            try
            {
                await StopStreamingCoreAsync();
            }
            finally
            {
                streamLock.Release();
            }
        }
        catch (ObjectDisposedException) { }
    }

    async Task StartStreamingAsync(int fps, int maxWidth, long quality, string codec, int bitrateKbps)
    {
        if (connectionClosed || ws.State != WebSocketState.Open) return;
        await streamLock.WaitAsync();
        try
        {
            await StopStreamingCoreAsync();
            if (connectionClosed || ws.State != WebSocketState.Open) return;

            var cts = new CancellationTokenSource();
            streamCts = cts;

            string? ffmpegPath = string.Equals(codec, "h264", StringComparison.OrdinalIgnoreCase)
                ? H264Streamer.FindFfmpegPath()
                : null;

            streamTask = Task.Run(async () =>
            {
                if (ffmpegPath is not null)
                {
                    await SendJsonAsync(new { type = "stream_info", codec = "h264", fps, maxWidth, bitrateKbps }, cts.Token);
                    bool ok = await H264Streamer.RunAsync(
                        ffmpegPath,
                        fps,
                        maxWidth,
                        bitrateKbps,
                        async (packet, token) =>
                        {
                            if (connectionClosed || ws.State != WebSocketState.Open) return;
                            if (await sendLock.WaitAsync(TimeSpan.FromMilliseconds(250), token))
                            {
                                try
                                {
                                    if (!connectionClosed && ws.State == WebSocketState.Open)
                                    {
                                        using var sendTimeout = CancellationTokenSource.CreateLinkedTokenSource(token);
                                        sendTimeout.CancelAfter(TimeSpan.FromSeconds(1));
                                        await ws.SendAsync(packet, WebSocketMessageType.Binary, true, sendTimeout.Token);
                                    }
                                }
                                finally
                                {
                                    sendLock.Release();
                                }
                            }
                        },
                        cts.Token);

                    if (ok || cts.IsCancellationRequested || connectionClosed || ws.State != WebSocketState.Open)
                    {
                        return;
                    }
                    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] H.264 unavailable, falling back to JPEG.");
                }

                streamer.ResetChangeDetection();
                await SendJsonAsync(new { type = "stream_info", codec = "jpeg", fps, maxWidth }, cts.Token);
                int delayMs = Math.Clamp((int)Math.Round(1000.0 / Math.Clamp(fps, 1, 60)), 16, 1000);
                bool firstFrame = true;

                while (!cts.IsCancellationRequested && !connectionClosed && ws.State == WebSocketState.Open)
                {
                    var frameStart = Environment.TickCount64;
                    try
                    {
                        ReadOnlyMemory<byte> jpeg = streamer.CaptureJpegIfChangedSafe(maxWidth, quality, force: firstFrame);
                        firstFrame = false;

                        if (!jpeg.IsEmpty && !cts.IsCancellationRequested && !connectionClosed && ws.State == WebSocketState.Open)
                        {
                            if (await sendLock.WaitAsync(TimeSpan.FromMilliseconds(60), cts.Token))
                            {
                                try
                                {
                                    if (!connectionClosed && ws.State == WebSocketState.Open)
                                    {
                                        using var sendTimeout = CancellationTokenSource.CreateLinkedTokenSource(cts.Token);
                                        sendTimeout.CancelAfter(TimeSpan.FromSeconds(1));
                                        await ws.SendAsync(jpeg, WebSocketMessageType.Binary, true, sendTimeout.Token);
                                    }
                                }
                                finally
                                {
                                    sendLock.Release();
                                }
                            }
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        if (cts.IsCancellationRequested) break;
                    }
                    catch (ObjectDisposedException)
                    {
                        break;
                    }
                    catch (WebSocketException)
                    {
                        break;
                    }
                    catch (Exception ex)
                    {
                        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Stream error: {ex.Message}");
                        try { await Task.Delay(250, cts.Token); } catch (OperationCanceledException) { break; }
                    }

                    int elapsed = (int)(Environment.TickCount64 - frameStart);
                    int wait = Math.Max(5, delayMs - elapsed);
                    try
                    {
                        await frameSignal.WaitAsync(wait, cts.Token);
                    }
                    catch (OperationCanceledException) { break; }
                    catch (ObjectDisposedException) { break; }
                }
            }, cts.Token);
        }
        finally
        {
            streamLock.Release();
        }
    }

    try
    {
        // Send challenge immediately; client must prove knowledge of PIN via HMAC-SHA256(PIN, nonce)
        await SendJsonAsync(new { type = "auth_challenge", nonce = nonceHex, algo = "hmac-sha256" }, context.RequestAborted);

        var buffer = new byte[16 * 1024];
        using var messageMs = new MemoryStream();
        const int MaxMessageSize = 64 * 1024;

        while (ws.State == WebSocketState.Open)
        {
            messageMs.SetLength(0);
            WebSocketReceiveResult result;
            do
            {
                using var receiveCts = CancellationTokenSource.CreateLinkedTokenSource(context.RequestAborted);
                if (!authenticated)
                {
                    var remaining = authDeadline - DateTimeOffset.UtcNow;
                    if (remaining <= TimeSpan.Zero)
                    {
                        await SendJsonAsync(new { type = "auth_error", message = "Hết thời gian xác thực" }, CancellationToken.None);
                        return;
                    }
                    receiveCts.CancelAfter(remaining);
                }

                result = await ws.ReceiveAsync(buffer, receiveCts.Token);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    await ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "Bye", CancellationToken.None);
                    return;
                }
                if (messageMs.Length + result.Count > MaxMessageSize)
                {
                    await ws.CloseAsync(WebSocketCloseStatus.MessageTooBig, "Payload too large", CancellationToken.None);
                    return;
                }
                messageMs.Write(buffer, 0, result.Count);
            }
            while (!result.EndOfMessage);

            if (result.MessageType != WebSocketMessageType.Text) continue;

            string json = Encoding.UTF8.GetString(messageMs.GetBuffer(), 0, (int)messageMs.Length);
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            string type = root.TryGetProperty("type", out var tProp) ? tProp.GetString() ?? "" : "";

            if (type == "auth")
            {
                if (IsBanned(remoteIp, out int waitSec))
                {
                    await SendJsonAsync(new { type = "auth_error", message = $"Nhập sai quá nhiều. Thử lại sau {waitSec}s." }, context.RequestAborted);
                    return;
                }

                bool valid = false;
                if (root.TryGetProperty("proof", out var proofProp) && proofProp.ValueKind == JsonValueKind.String)
                {
                    string providedHex = (proofProp.GetString() ?? "").Trim();
                    try
                    {
                        byte[] providedBytes = Convert.FromHexString(providedHex);
                        if (providedBytes.Length == expectedProof.Length)
                        {
                            valid = CryptographicOperations.FixedTimeEquals(providedBytes, expectedProof);
                        }
                    }
                    catch { }
                }
                // Plaintext PIN fallback disabled intentionally so PIN is never accepted in clear text!

                if (valid)
                {
                    failedAttempts.TryRemove(remoteIp, out _);
                    authenticated = true;
                    var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
                    await SendJsonAsync(new
                    {
                        type = "auth_ok",
                        machine = Environment.MachineName,
                        width = bounds.Width,
                        height = bounds.Height
                    }, context.RequestAborted);
                    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client authenticated (HMAC): {remoteIp}");
                }
                else
                {
                    int left = RecordFailedAttempt(remoteIp);
                    if (left <= 0)
                    {
                        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] BANNED IP for 5 min after failed auth: {remoteIp}");
                        await SendJsonAsync(new { type = "auth_error", message = "Sai mã PIN quá 5 lần. Đã khóa IP này 5 phút." }, context.RequestAborted);
                        await ws.CloseAsync(WebSocketCloseStatus.PolicyViolation, "Banned", CancellationToken.None);
                        return;
                    }
                    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Failed auth from {remoteIp} ({left} attempts left)");
                    await SendJsonAsync(new { type = "auth_error", message = $"Sai mã PIN (còn {left} lần thử)" }, context.RequestAborted);
                }
                continue;
            }

            if (type == "ping")
            {
                await SendJsonAsync(new { type = "pong" }, context.RequestAborted);
                continue;
            }

            if (!authenticated)
            {
                await SendJsonAsync(new { type = "error", message = "Not authenticated" }, context.RequestAborted);
                continue;
            }

            switch (type)
            {
                case "mouse_move":
                    int dx = GetInt(root, "dx");
                    int dy = GetInt(root, "dy");
                    NativeInput.MoveRelative(dx, dy);
                    WakeStreamer();
                    break;

                case "mouse_abs":
                    double nx = GetDouble(root, "x");
                    double ny = GetDouble(root, "y");
                    NativeInput.MoveAbsoluteNormalized(nx, ny);
                    WakeStreamer();
                    break;

                case "mouse_click":
                    string button = GetString(root, "button", "left");
                    string action = GetString(root, "action", "click");
                    NativeInput.MouseButton(button, action);
                    WakeStreamer();
                    break;

                case "mouse_scroll":
                    int sdx = GetInt(root, "dx");
                    int sdy = GetInt(root, "dy");
                    NativeInput.Scroll(sdx, sdy);
                    WakeStreamer();
                    break;

                case "text":
                    NativeInput.TypeText(GetString(root, "text", ""));
                    WakeStreamer();
                    break;

                case "key":
                    string key = GetString(root, "key", "");
                    string[]? mods = null;
                    if (root.TryGetProperty("mods", out var modsProp) && modsProp.ValueKind == JsonValueKind.Array)
                    {
                        mods = modsProp.EnumerateArray()
                            .Where(e => e.ValueKind == JsonValueKind.String)
                            .Select(e => e.GetString()!)
                            .ToArray();
                    }
                    NativeInput.SendKey(key, mods);
                    WakeStreamer();
                    break;

                case "screen_start":
                    int fps = GetInt(root, "fps", 30);
                    int maxWidth = GetInt(root, "maxWidth", 1280);
                    long quality = GetInt(root, "quality", 70);
                    string codec = GetString(root, "codec", "jpeg");
                    int bitrate = GetInt(root, "bitrate", maxWidth >= 1600 ? 3500 : 1200);
                    await StartStreamingAsync(fps, maxWidth, quality, codec, bitrate);
                    break;

                case "screen_stop":
                    await StopStreamingAsync();
                    break;

                case "system":
                    string sysAction = GetString(root, "action", "");
                    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] System action: {sysAction}");
                    NativeInput.SystemAction(sysAction);
                    break;
            }
        }
    }
    catch (WebSocketException) { }
    catch (OperationCanceledException) { }
    catch (Exception ex)
    {
        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client error ({remoteIp}): {ex.Message}");
    }
    finally
    {
        connectionClosed = true;
        await StopStreamingAsync();
        frameSignal.Dispose();
        sendLock.Dispose();
        streamLock.Dispose();
        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client disconnected: {remoteIp}");
    }
});

app.Run();

bool IsBanned(string ip, out int secondsLeft)
{
    secondsLeft = 0;
    if (failedAttempts.TryGetValue(ip, out var entry) && entry.BannedUntil > DateTimeOffset.UtcNow)
    {
        secondsLeft = Math.Max(1, (int)Math.Ceiling((entry.BannedUntil - DateTimeOffset.UtcNow).TotalSeconds));
        return true;
    }
    return false;
}

int RecordFailedAttempt(string ip)
{
    var updated = failedAttempts.AddOrUpdate(
        ip,
        _ => (1, DateTimeOffset.MinValue),
        (_, old) =>
        {
            if (old.BannedUntil != DateTimeOffset.MinValue && old.BannedUntil <= DateTimeOffset.UtcNow)
            {
                return (1, DateTimeOffset.MinValue);
            }
            int next = old.Count + 1;
            return next >= MaxFailedAttempts
                ? (next, DateTimeOffset.UtcNow.Add(banDuration))
                : (next, DateTimeOffset.MinValue);
        });
    return Math.Max(0, MaxFailedAttempts - updated.Count);
}

static string NormalizeIpString(IPAddress? ip)
{
    if (ip is null) return "unknown";
    if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
    return ip.ToString();
}

static bool IsTrustedClient(IPAddress? ip, bool allowLan)
{
    if (ip is null) return false;
    if (ip.IsIPv4MappedToIPv6) ip = ip.MapToIPv4();
    if (IPAddress.IsLoopback(ip)) return true;

    byte[] bytes = ip.GetAddressBytes();
    if (ip.AddressFamily == AddressFamily.InterNetwork && bytes.Length == 4)
    {
        // Tailscale CGNAT range: 100.64.0.0/10 (WireGuard end-to-end encrypted)
        if (bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127)
        {
            return true;
        }

        // Only allow RFC1918 LAN IPs when explicitly opted in via --allow-lan
        if (allowLan)
        {
            if (bytes[0] == 192 && bytes[1] == 168) return true;
            if (bytes[0] == 10) return true;
            if (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) return true;
        }
    }

    return false;
}

static IEnumerable<string> GetLocalIPv4Addresses(bool includeLan)
{
    var results = new List<string>();
    try
    {
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up ||
                ni.NetworkInterfaceType == NetworkInterfaceType.Loopback)
            {
                continue;
            }

            foreach (var ua in ni.GetIPProperties().UnicastAddresses)
            {
                if (ua.Address.AddressFamily == AddressFamily.InterNetwork &&
                    !IPAddress.IsLoopback(ua.Address))
                {
                    if (includeLan || IsTrustedClient(ua.Address, allowLan: false))
                    {
                        results.Add(ua.Address.ToString());
                    }
                }
            }
        }
    }
    catch { }

    if (results.Count == 0)
    {
        results.Add("127.0.0.1");
    }
    return results.Distinct();
}

static int GetInt(JsonElement root, string prop, int fallback = 0)
    => root.TryGetProperty(prop, out var el) && el.TryGetInt32(out int v) ? v : fallback;

static double GetDouble(JsonElement root, string prop, double fallback = 0)
    => root.TryGetProperty(prop, out var el) && el.TryGetDouble(out double v) ? v : fallback;

static string GetString(JsonElement root, string prop, string fallback = "")
    => root.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() ?? fallback : fallback;

static void EnablePerMonitorDpiAwareness()
{
    try
    {
        // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
        if (!SetProcessDpiAwarenessContext((nint)(-4)))
        {
            SetProcessDPIAware();
        }
    }
    catch
    {
        try { SetProcessDPIAware(); } catch { }
    }

    [DllImport("user32.dll")]
    static extern bool SetProcessDpiAwarenessContext(nint dpiContext);

    [DllImport("user32.dll")]
    static extern bool SetProcessDPIAware();
}
