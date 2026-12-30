using System.Diagnostics;

namespace WindowsAgent;

internal sealed class H264Streamer
{
    public const byte PacketTypeH264 = 0x02;

    public static string? FindFfmpegPath()
    {
        // 1. Check PATH
        string? envPath = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(envPath))
        {
            foreach (string dir in envPath.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    string candidate = Path.Combine(dir.Trim(), "ffmpeg.exe");
                    if (File.Exists(candidate)) return candidate;
                }
                catch { }
            }
        }

        // 2. Check common WinGet / Chocolatey install paths
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string wingetPackages = Path.Combine(localAppData, "Microsoft", "WinGet", "Packages");
        if (Directory.Exists(wingetPackages))
        {
            try
            {
                var found = Directory.EnumerateFiles(wingetPackages, "ffmpeg.exe", SearchOption.AllDirectories)
                    .FirstOrDefault();
                if (found is not null) return found;
            }
            catch { }
        }

        string wingetLinks = Path.Combine(localAppData, "Microsoft", "WinGet", "Links", "ffmpeg.exe");
        if (File.Exists(wingetLinks)) return wingetLinks;

        return null;
    }

    public static string BuildArgs(string mode, int fps, int maxWidth, int bitrateKbps)
    {
        fps = Math.Clamp(fps, 10, 60);
        maxWidth = Math.Clamp(maxWidth, 640, 1920);
        bitrateKbps = Math.Clamp(bitrateKbps, 400, 8000);
        int bufSize = bitrateKbps;
        int gop = Math.Max(30, fps * 2);

        // Ensure even dimensions for H.264 4:2:0
        string scaleFilter = $"scale='min({maxWidth},iw)':-2";

        return mode switch
        {
            // GPU capture (DXGI Desktop Duplication) + Intel QuickSync hardware encoder
            "ddagrab_qsv" =>
                $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay " +
                $"-filter_complex \"ddagrab=framerate={fps}:draw_mouse=1,hwdownload,format=bgra,{scaleFilter},format=nv12\" " +
                $"-c:v h264_qsv -preset veryfast -low_power 0 -look_ahead 0 -async_depth 1 " +
                $"-b:v {bitrateKbps}k -maxrate {bitrateKbps}k -bufsize {bufSize}k " +
                $"-bf 0 -g {gop} -profile:v main -f h264 pipe:1",

            // GDI capture + Intel QuickSync hardware encoder (very reliable on all Windows builds)
            "gdigrab_qsv" =>
                $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay " +
                $"-f gdigrab -framerate {fps} -draw_mouse 1 -i desktop " +
                $"-vf \"{scaleFilter},format=nv12\" " +
                $"-c:v h264_qsv -preset veryfast -low_power 0 -look_ahead 0 -async_depth 1 " +
                $"-b:v {bitrateKbps}k -maxrate {bitrateKbps}k -bufsize {bufSize}k " +
                $"-bf 0 -g {gop} -profile:v main -f h264 pipe:1",

            // Pure software fallback: ultralow-latency x264
            _ =>
                $"-hide_banner -loglevel error -fflags nobuffer -flags low_delay " +
                $"-f gdigrab -framerate {fps} -draw_mouse 1 -i desktop " +
                $"-vf \"{scaleFilter},format=yuv420p\" " +
                $"-c:v libx264 -preset ultrafast -tune zerolatency " +
                $"-b:v {bitrateKbps}k -maxrate {bitrateKbps}k -bufsize {bufSize}k " +
                $"-bf 0 -g {gop} -profile:v baseline -f h264 pipe:1"
        };
    }

    public static async Task<bool> RunAsync(
        string ffmpegPath,
        int fps,
        int maxWidth,
        int bitrateKbps,
        Func<ReadOnlyMemory<byte>, CancellationToken, Task> sendChunkAsync,
        CancellationToken ct)
    {
        string[] modes = ["ddagrab_qsv", "gdigrab_qsv", "gdigrab_x264"];

        foreach (string mode in modes)
        {
            if (ct.IsCancellationRequested) return false;

            string args = BuildArgs(mode, fps, maxWidth, bitrateKbps);
            Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] H.264 trying mode={mode} ({maxWidth}px {fps}fps {bitrateKbps}k)");

            using var proc = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = ffmpegPath,
                    Arguments = args,
                    UseShellExecute = false,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    CreateNoWindow = true
                }
            };

            try
            {
                if (!proc.Start()) continue;
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] H.264 failed to start ({mode}): {ex.Message}");
                continue;
            }

            // Drain stderr asynchronously so ffmpeg never blocks
            _ = Task.Run(async () =>
            {
                try
                {
                    string err = await proc.StandardError.ReadToEndAsync();
                    if (!string.IsNullOrWhiteSpace(err) && !ct.IsCancellationRequested)
                    {
                        Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] ffmpeg({mode}): {err.Trim()}");
                    }
                }
                catch { }
            });

            bool sentAnyBytes = false;
            try
            {
                Stream stdout = proc.StandardOutput.BaseStream;
                byte[] buffer = new byte[1 + 64 * 1024];
                buffer[0] = PacketTypeH264;

                while (!ct.IsCancellationRequested)
                {
                    int read = await stdout.ReadAsync(buffer.AsMemory(1, buffer.Length - 1), ct);
                    if (read <= 0) break;

                    sentAnyBytes = true;
                    await sendChunkAsync(buffer.AsMemory(0, 1 + read), ct);
                }

                if (sentAnyBytes)
                {
                    return true;
                }
            }
            catch (OperationCanceledException)
            {
                return sentAnyBytes;
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[{DateTime.Now:HH:mm:ss}] H.264 stream error ({mode}): {ex.Message}");
            }
            finally
            {
                try
                {
                    if (!proc.HasExited) proc.Kill(entireProcessTree: true);
                }
                catch { }
            }
        }

        return false;
    }
}
