using System.Drawing.Drawing2D;
using System.Drawing.Imaging;

namespace WindowsAgent;

internal sealed class ScreenStreamer
{
    private static readonly ImageCodecInfo? JpegCodec =
        ImageCodecInfo.GetImageEncoders().FirstOrDefault(e => e.FormatID == ImageFormat.Jpeg.Guid);

    public byte[]? CaptureJpegSafe(int maxWidth = 1280, long quality = 55)
    {
        try
        {
            return CaptureJpeg(maxWidth, quality);
        }
        catch
        {
            // Lock screen / UAC / session switch temporarily denies CopyFromScreen
            return null;
        }
    }

    public byte[] CaptureJpeg(int maxWidth = 1280, long quality = 55)
    {
        var bounds = Screen.PrimaryScreen?.Bounds ?? new Rectangle(0, 0, 1920, 1080);
        quality = Math.Clamp(quality, 20, 95);
        maxWidth = Math.Clamp(maxWidth, 320, 3840);

        using var raw = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb);
        using (var g = Graphics.FromImage(raw))
        {
            g.CopyFromScreen(bounds.Location, Point.Empty, bounds.Size, CopyPixelOperation.SourceCopy);

            // Draw a subtle cursor dot so the user sees pointer position on iPhone.
            var cursor = Cursor.Position;
            if (bounds.Contains(cursor))
            {
                int cx = cursor.X - bounds.Left;
                int cy = cursor.Y - bounds.Top;
                using var fill = new SolidBrush(Color.FromArgb(235, 255, 255, 255));
                using var stroke = new Pen(Color.FromArgb(235, 0, 0, 0), 2f);
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.FillEllipse(fill, cx - 6, cy - 6, 12, 12);
                g.DrawEllipse(stroke, cx - 6, cy - 6, 12, 12);
            }
        }

        Bitmap toEncode = raw;
        Bitmap? resized = null;
        if (raw.Width > maxWidth)
        {
            int targetH = (int)Math.Round(raw.Height * (maxWidth / (double)raw.Width));
            resized = new Bitmap(maxWidth, Math.Max(1, targetH), PixelFormat.Format24bppRgb);
            using var rg = Graphics.FromImage(resized);
            rg.InterpolationMode = InterpolationMode.Bilinear;
            rg.DrawImage(raw, 0, 0, resized.Width, resized.Height);
            toEncode = resized;
        }

        try
        {
            using var ms = new MemoryStream(64 * 1024);
            if (JpegCodec is not null)
            {
                using var encParams = new EncoderParameters(1);
                encParams.Param[0] = new EncoderParameter(Encoder.Quality, quality);
                toEncode.Save(ms, JpegCodec, encParams);
            }
            else
            {
                toEncode.Save(ms, ImageFormat.Jpeg);
            }
            return ms.ToArray();
        }
        finally
        {
            resized?.Dispose();
        }
    }
}
