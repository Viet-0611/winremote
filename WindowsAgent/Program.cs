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
}

string pin = string.IsNullOrWhiteSpace(customPin)
    ? RandomNumberGenerator.GetInt32(100000, 999999).ToString()
    : customPin.Trim();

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
Console.WriteLine("Local URLs :");
foreach (string ip in GetLocalIPv4Addresses())
{
    Console.WriteLine($"  ws://{ip}:{port}/ws");
}
Console.WriteLine("============================================");
Console.WriteLine("Waiting for iPhone client... (Ctrl+C to quit)");

app.MapGet("/", () => Results.Ok(new
{
    name = Environment.MachineName,
    service = "WinRemote",
    port,
    websocket = "/ws",
    screen = Screen.PrimaryScreen?.Bounds is { } b ? new { width = b.Width, height = b.Height } : null
}));

app.Map("/ws", async context =>
{
    if (!context.WebSockets.IsWebSocketRequest)
    {
        context.Response.StatusCode = StatusCodes.Status400BadRequest;
        return;
    }

    using var ws = await context.WebSockets.AcceptWebSocketAsync();
    string remoteIp = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client connected: {remoteIp}");

    bool authenticated = false;
    var sendLock = new SemaphoreSlim(1, 1);
    CancellationTokenSource? streamCts = null;
    Task? streamTask = null;

    async Task SendJsonAsync(object payload, CancellationToken ct)
    {
        if (ws.State != WebSocketState.Open) return;
        byte[] data = JsonSerializer.SerializeToUtf8Bytes(payload);
        await sendLock.WaitAsync(ct);
        try
        {
            if (ws.State == WebSocketState.Open)
            {
                await ws.SendAsync(data, WebSocketMessageType.Text, true, ct);
            }
        }
        finally
        {
            sendLock.Release();
        }
    }

    async Task StopStreamingAsync()
    {
        if (streamCts is not null)
        {
            await streamCts.CancelAsync();
            if (streamTask is not null)
            {
                try { await streamTask; } catch { }
            }
            streamCts.Dispose();
            streamCts = null;
            streamTask = null;
        }
    }

    void StartStreaming(int fps, int maxWidth, long quality)
    {
        _ = Task.Run(async () =>
        {
            await StopStreamingAsync();
            var cts = new CancellationTokenSource();
            streamCts = cts;
            int delayMs = Math.Clamp((int)Math.Round(1000.0 / Math.Clamp(fps, 1, 30)), 33, 1000);

            streamTask = Task.Run(async () =>
            {
                while (!cts.IsCancellationRequested && ws.State == WebSocketState.Open)
                {
                    var frameStart = Environment.TickCount64;
                    try
                    {
                        byte[] jpeg = streamer.CaptureJpeg(maxWidth, quality);
                        await sendLock.WaitAsync(cts.Token);
                        try
                        {
                            if (ws.State == WebSocketState.Open)
                            {
                                await ws.SendAsync(jpeg, WebSocketMessageType.Binary, true, cts.Token);
                            }
                        }
                        finally
                        {
                            sendLock.Release();
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        break;
                    }
                    catch (Exception ex)
                    {
                        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Stream error: {ex.Message}");
                    }

                    int elapsed = (int)(Environment.TickCount64 - frameStart);
                    int wait = Math.Max(5, delayMs - elapsed);
                    try { await Task.Delay(wait, cts.Token); } catch (OperationCanceledException) { break; }
                }
            }, cts.Token);
        });
    }

    try
    {
        var buffer = new byte[16 * 1024];
        using var messageMs = new MemoryStream();

        while (ws.State == WebSocketState.Open)
        {
            messageMs.SetLength(0);
            WebSocketReceiveResult result;
            do
            {
                result = await ws.ReceiveAsync(buffer, context.RequestAborted);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    await ws.CloseAsync(WebSocketCloseStatus.NormalClosure, "Bye", CancellationToken.None);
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
                string providedPin = root.TryGetProperty("pin", out var pProp) ? pProp.GetString() ?? "" : "";
                if (string.Equals(providedPin.Trim(), pin, StringComparison.Ordinal))
                {
                    authenticated = true;
                    var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
                    await SendJsonAsync(new
                    {
                        type = "auth_ok",
                        machine = Environment.MachineName,
                        width = bounds.Width,
                        height = bounds.Height
                    }, context.RequestAborted);
                    Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client authenticated: {remoteIp}");
                }
                else
                {
                    await SendJsonAsync(new { type = "auth_error", message = "Invalid PIN" }, context.RequestAborted);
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
                    break;

                case "mouse_abs":
                    double nx = GetDouble(root, "x");
                    double ny = GetDouble(root, "y");
                    NativeInput.MoveAbsoluteNormalized(nx, ny);
                    break;

                case "mouse_click":
                    string button = GetString(root, "button", "left");
                    string action = GetString(root, "action", "click");
                    NativeInput.MouseButton(button, action);
                    break;

                case "mouse_scroll":
                    int sdx = GetInt(root, "dx");
                    int sdy = GetInt(root, "dy");
                    NativeInput.Scroll(sdx, sdy);
                    break;

                case "text":
                    NativeInput.TypeText(GetString(root, "text", ""));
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
                    break;

                case "screen_start":
                    int fps = GetInt(root, "fps", 10);
                    int maxWidth = GetInt(root, "maxWidth", 1280);
                    long quality = GetInt(root, "quality", 55);
                    StartStreaming(fps, maxWidth, quality);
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
        await StopStreamingAsync();
        sendLock.Dispose();
        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] Client disconnected: {remoteIp}");
    }
});

app.Run();

static IEnumerable<string> GetLocalIPv4Addresses()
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
                    results.Add(ua.Address.ToString());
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
