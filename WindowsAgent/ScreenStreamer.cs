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
    private readonly MemoryStream _encodeStream = new(128 * 1024);

    // Zero-allocation sparse pixel hash buffer (32 x 18 = 576 points)
    private const int SampleCols = 32;
    private const int SampleRows = 18;
    private readonly int[] _currSample = new int[SampleCols * SampleRows];
    private readonly int[] _prevSample = new int[SampleCols * SampleRows];
    private bool _hasPrevSample;

    private int _prevCursorX = -1;
    private int _prevCursorY = -1;
    private int _prevWidth = -1;
    private int _prevHeight = -1;
    private int _prevMaxWidth = -1;
    private long _prevQuality = -1;
    private long _lastSentTick;

    public void ResetChangeDetection()
    {
        _hasPrevSample = false;
        _lastSentTick = 0;
    }

    public ReadOnlyMemory<byte> CaptureJpegIfChangedSafe(int maxWidth = 1280, long quality = 70, bool force = false)
    {
        try
        {
            return CaptureJpegIfChanged(maxWidth, quality, force);
        }
        catch
        {
            return ReadOnlyMemory<byte>.Empty;
        }
    }

    public ReadOnlyMemory<byte> CaptureJpegIfChanged(int maxWidth = 1280, long quality = 70, bool force = false)
    {
        var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        quality = Math.Clamp(quality, 25, 95);
        maxWidth = Math.Clamp(maxWidth, 320, 3840);

        // Format32bppPArgb matches Windows DWM native surface format — much faster CopyFromScreen than 24bppRgb
        if (_rawBitmap is null || _rawBitmap.Width != bounds.Width || _rawBitmap.Height != bounds.Height)
        {
            _rawBitmap?.Dispose();
            _rawBitmap = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppPArgb);
            _hasPrevSample = false;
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
                using var fill = new SolidBrush(Color.FromArgb(245, 255, 255, 255));
                using var stroke = new Pen(Color.FromArgb(245, 0, 0, 0), 2f);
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

        bool pixelsChanged = UpdateAndCompareSample(_rawBitmap);

        if (!force && !settingsChanged && !cursorMoved && !pixelsChanged && !heartbeatDue)
        {
            return ReadOnlyMemory<byte>.Empty;
        }

        Array.Copy(_currSample, _prevSample, _currSample.Length);
        _hasPrevSample = true;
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
                _resizedBitmap = new Bitmap(maxWidth, targetH, PixelFormat.Format32bppPArgb);
            }

            using (var rg = Graphics.FromImage(_resizedBitmap))
            {
                rg.CompositingMode = CompositingMode.SourceCopy;
                rg.CompositingQuality = CompositingQuality.HighSpeed;
                rg.InterpolationMode = InterpolationMode.Bilinear;
                rg.PixelOffsetMode = PixelOffsetMode.HighSpeed;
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

        return new ReadOnlyMemory<byte>(_encodeStream.GetBuffer(), 0, (int)_encodeStream.Length);
    }

    private bool UpdateAndCompareSample(Bitmap bmp)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
        bool changed = !_hasPrevSample;
        try
        {
            int idx = 0;
            int stride = data.Stride;
            nint scan0 = data.Scan0;
            int w = bmp.Width;
            int h = bmp.Height;

            for (int r = 0; r < SampleRows; r++)
            {
                int y = Math.Clamp((int)((r + 0.5) * h / SampleRows), 0, h - 1);
                int rowOffset = y * stride;

                for (int c = 0; c < SampleCols; c++)
                {
                    int x = Math.Clamp((int)((c + 0.5) * w / SampleCols), 0, w - 1);
                    int pixel = Marshal.ReadInt32(scan0, rowOffset + (x << 2));
                    _currSample[idx] = pixel;
                    if (!changed && pixel != _prevSample[idx])
                    {
                        changed = true;
                    }
                    idx++;
                }
            }
        }
        finally
        {
            bmp.UnlockBits(data);
        }

        return changed;
    }

    public void Dispose()
    {
        _rawBitmap?.Dispose();
        _resizedBitmap?.Dispose();
        _encodeStream.Dispose();
    }
}
