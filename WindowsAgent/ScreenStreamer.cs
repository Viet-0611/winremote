using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace WindowsAgent;

internal sealed class ScreenStreamer : IDisposable
{
    private static readonly ImageCodecInfo? JpegCodec =
        ImageCodecInfo.GetImageEncoders().FirstOrDefault(e => e.FormatID == ImageFormat.Jpeg.Guid);

    private Bitmap? _rawBitmap;
    private Bitmap? _resizedBitmap;
    private readonly MemoryStream _encodeStream = new(64 * 1024);

    private byte[]? _prevSample;
    private int _prevCursorX = -1;
    private int _prevCursorY = -1;
    private int _prevWidth = -1;
    private int _prevHeight = -1;
    private int _prevMaxWidth = -1;
    private long _prevQuality = -1;
    private long _lastSentTick;

    public void ResetChangeDetection()
    {
        _prevSample = null;
        _lastSentTick = 0;
    }

    public byte[]? CaptureJpegIfChangedSafe(int maxWidth = 1280, long quality = 72, bool force = false)
    {
        try
        {
            return CaptureJpegIfChanged(maxWidth, quality, force);
        }
        catch
        {
            // Lock screen / UAC / session switch temporarily denies CopyFromScreen
            return null;
        }
    }

    public byte[]? CaptureJpegIfChanged(int maxWidth = 1280, long quality = 72, bool force = false)
    {
        var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        quality = Math.Clamp(quality, 25, 95);
        maxWidth = Math.Clamp(maxWidth, 320, 3840);

        if (_rawBitmap is null || _rawBitmap.Width != bounds.Width || _rawBitmap.Height != bounds.Height)
        {
            _rawBitmap?.Dispose();
            _rawBitmap = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb);
            _prevSample = null;
        }

        int cx = -1, cy = -1;
        using (var g = Graphics.FromImage(_rawBitmap))
        {
            g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size, CopyPixelOperation.SourceCopy);

            var cursor = Cursor.Position;
            if (bounds.Contains(cursor))
            {
                cx = cursor.X - bounds.Left;
                cy = cursor.Y - bounds.Top;
                using var fill = new SolidBrush(Color.FromArgb(240, 255, 255, 255));
                using var stroke = new Pen(Color.FromArgb(240, 0, 0, 0), 2f);
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.FillEllipse(fill, cx - 5, cy - 5, 10, 10);
                g.DrawEllipse(stroke, cx - 5, cy - 5, 10, 10);
            }
        }

        long now = Environment.TickCount64;
        bool settingsChanged =
            bounds.Width != _prevWidth ||
            bounds.Height != _prevHeight ||
            maxWidth != _prevMaxWidth ||
            quality != _prevQuality;

        bool cursorMoved = cx != _prevCursorX || cy != _prevCursorY;
        bool heartbeatDue = (now - _lastSentTick) >= 2500;

        byte[] sample = ComputeFastSample(_rawBitmap);
        bool pixelsChanged = _prevSample is null || !SampleEquals(sample, _prevSample);

        if (!force && !settingsChanged && !cursorMoved && !pixelsChanged && !heartbeatDue)
        {
            // Screen is idle: skip JPEG encoding and save 100% bandwidth (great for 5G)
            return null;
        }

        _prevSample = sample;
        _prevCursorX = cx;
        _prevCursorY = cy;
        _prevWidth = bounds.Width;
        _prevHeight = bounds.Height;
        _prevMaxWidth = maxWidth;
        _prevQuality = quality;
        _lastSentTick = now;

        Bitmap toEncode = _rawBitmap;
        if (_rawBitmap.Width > maxWidth)
        {
            int targetH = Math.Max(1, (int)Math.Round(_rawBitmap.Height * (maxWidth / (double)_rawBitmap.Width)));
            if (_resizedBitmap is null || _resizedBitmap.Width != maxWidth || _resizedBitmap.Height != targetH)
            {
                _resizedBitmap?.Dispose();
                _resizedBitmap = new Bitmap(maxWidth, targetH, PixelFormat.Format24bppRgb);
            }

            using (var rg = Graphics.FromImage(_resizedBitmap))
            {
                rg.CompositingMode = CompositingMode.SourceCopy;
                rg.CompositingQuality = CompositingQuality.HighSpeed;
                rg.InterpolationMode = InterpolationMode.Bilinear;
                rg.PixelOffsetMode = PixelOffsetMode.HighQuality;
                rg.DrawImage(_rawBitmap, 0, 0, _resizedBitmap.Width, _resizedBitmap.Height);
            }
            toEncode = _resizedBitmap;
        }

        _encodeStream.SetLength(0);
        if (JpegCodec is not null)
        {
            using var encParams = new EncoderParameters(1);
            encParams.Param[0] = new EncoderParameter(Encoder.Quality, quality);
            toEncode.Save(_encodeStream, JpegCodec, encParams);
        }
        else
        {
            toEncode.Save(_encodeStream, ImageFormat.Jpeg);
        }

        return _encodeStream.ToArray();
    }

    private static byte[] ComputeFastSample(Bitmap bmp)
    {
        // Sample a fast sparse grid across the frame (~2,400 bytes) in <0.5ms
        const int cols = 40;
        const int rows = 20;
        var sample = new byte[cols * rows * 3];

        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        try
        {
            int stride = Math.Abs(data.Stride);
            int rowBytes = bmp.Width * 3;
            byte[] lineBuf = new byte[rowBytes];
            int idx = 0;

            for (int r = 0; r < rows; r++)
            {
                int y = (int)((r + 0.5) * bmp.Height / rows);
                y = Math.Clamp(y, 0, bmp.Height - 1);
                nint rowPtr = data.Scan0 + y * data.Stride;
                Marshal.Copy(rowPtr, lineBuf, 0, rowBytes);

                for (int c = 0; c < cols; c++)
                {
                    int x = (int)((c + 0.5) * bmp.Width / cols);
                    x = Math.Clamp(x, 0, bmp.Width - 1) * 3;
                    sample[idx++] = lineBuf[x];
                    sample[idx++] = lineBuf[x + 1];
                    sample[idx++] = lineBuf[x + 2];
                }
            }
        }
        finally
        {
            bmp.UnlockBits(data);
        }

        return sample;
    }

    private static bool SampleEquals(byte[] a, byte[] b)
    {
        if (a.Length != b.Length) return false;
        // Tolerate tiny sub-pixel noise (<=2) while catching any real UI/text update
        for (int i = 0; i < a.Length; i++)
        {
            int diff = a[i] - b[i];
            if (diff > 2 || diff < -2) return false;
        }
        return true;
    }

    public void Dispose()
    {
        _rawBitmap?.Dispose();
        _resizedBitmap?.Dispose();
        _encodeStream.Dispose();
    }
}
