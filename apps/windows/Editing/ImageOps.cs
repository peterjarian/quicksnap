using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;

namespace QuickSnap;

/// A rectangle with a top-left origin. Unlike `System.Windows.Rect` it has no special "empty" value.
readonly record struct RectD(double X, double Y, double W, double H)
{
    public double MaxX => X + W;
    public double MaxY => Y + H;

    /// With a positive width and height, whichever corner it was given from.
    public RectD Standardized => new(W < 0 ? X + W : X, H < 0 ? Y + H : Y, Math.Abs(W), Math.Abs(H));

    /// The overlap, or null when there's none.
    public RectD? Intersect(RectD o)
    {
        double x0 = Math.Max(X, o.X), y0 = Math.Max(Y, o.Y), x1 = Math.Min(MaxX, o.MaxX), y1 = Math.Min(MaxY, o.MaxY);
        return x1 > x0 && y1 > y0 ? new RectD(x0, y0, x1 - x0, y1 - y0) : null;
    }

    public RectD Union(RectD o)
    {
        double x0 = Math.Min(X, o.X), y0 = Math.Min(Y, o.Y);
        return new RectD(x0, y0, Math.Max(MaxX, o.MaxX) - x0, Math.Max(MaxY, o.MaxY) - y0);
    }

    public RectD Scaled(double k) => new(X * k, Y * k, W * k, H * k);
}

/// Image work on frozen WPF bitmaps (always 32-bit BGRA at 96 dpi), usable from any thread.
static class ImageOps
{
    // MARK: Decoding and encoding

    public static BitmapSource? Load(string path)
    {
        try { return Decode(File.ReadAllBytes(path)); } catch { return null; }
    }

    /// Decodes fully now, so the bytes (or the file they came from) can go away.
    public static BitmapSource? Decode(byte[] data)
    {
        try
        {
            using var stream = new MemoryStream(data);
            var frame = BitmapDecoder.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad).Frames[0];
            return Normalize(frame);
        }
        catch { return null; }
    }

    /// A frozen BGRA copy at 96 dpi, so one image pixel is always one drawing unit.
    public static BitmapSource Normalize(BitmapSource source)
    {
        BitmapSource bgra = source.Format == PixelFormats.Bgra32 ? source : new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
        if (bgra == source && source.IsFrozen && Math.Abs(source.DpiX - 96) < 0.01 && Math.Abs(source.DpiY - 96) < 0.01) return source;
        var pixels = Pixels(bgra);
        return FromPixels(pixels, bgra.PixelWidth, bgra.PixelHeight);
    }

    public static BitmapSource FromPixels(byte[] bgra, int width, int height)
    {
        var bmp = BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgra32, null, bgra, width * 4);
        bmp.Freeze();
        return bmp;
    }

    /// The image's pixels as BGRA bytes.
    public static byte[] Pixels(BitmapSource image)
    {
        BitmapSource bgra = image.Format == PixelFormats.Bgra32 ? image : new FormatConvertedBitmap(image, PixelFormats.Bgra32, null, 0);
        var pixels = new byte[bgra.PixelWidth * bgra.PixelHeight * 4];
        bgra.CopyPixels(pixels, bgra.PixelWidth * 4, 0);
        return pixels;
    }

    public static byte[] Png(BitmapSource image) => Encode(new PngBitmapEncoder(), image);

    public static byte[] Jpeg(BitmapSource image, double quality = 0.9) =>
        Encode(new JpegBitmapEncoder { QualityLevel = (int)Math.Round(Math.Clamp(quality, 0.01, 1) * 100) }, image);

    private static byte[] Encode(BitmapEncoder encoder, BitmapSource image)
    {
        encoder.Frames.Add(BitmapFrame.Create(image));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }

    // MARK: Geometry

    /// Crops to a pixel rectangle (rounded outward, clamped to the image). Too small a result leaves the image as it is.
    public static BitmapSource Crop(BitmapSource image, RectD r)
    {
        var s = r.Standardized;
        var integral = new RectD(Math.Floor(s.X), Math.Floor(s.Y), Math.Ceiling(s.MaxX) - Math.Floor(s.X), Math.Ceiling(s.MaxY) - Math.Floor(s.Y));
        if (integral.Intersect(new RectD(0, 0, image.PixelWidth, image.PixelHeight)) is not { W: >= 2, H: >= 2 } rect) return image;
        var cropped = new CroppedBitmap(image, new Int32Rect((int)rect.X, (int)rect.Y, (int)rect.W, (int)rect.H));
        return Normalize(cropped);
    }

    /// Crops to a rectangle given in 0...1 of the width and height (the crop window).
    public static BitmapSource CropNormalized(BitmapSource image, RectD unit) =>
        Crop(image, new RectD(unit.X * image.PixelWidth, unit.Y * image.PixelHeight, unit.W * image.PixelWidth, unit.H * image.PixelHeight));

    public static BitmapSource Scale(BitmapSource image, double factor)
    {
        var f = Math.Clamp(factor, 0.05, 4);
        if (Math.Abs(f - 1) <= 0.001) return image;
        int w = Math.Max(1, (int)(image.PixelWidth * f)), h = Math.Max(1, (int)(image.PixelHeight * f));
        return Render(w, h, dc =>
        {
            RenderOptions.SetBitmapScalingMode(dc.Visual, BitmapScalingMode.HighQuality);
            dc.Context.DrawImage(image, new Rect(0, 0, w, h));
        });
    }

    public static BitmapSource Resized(BitmapSource image, double longEdge)
    {
        double edge = Math.Max(image.PixelWidth, image.PixelHeight);
        return edge > longEdge ? Scale(image, longEdge / edge) : image;
    }

    // MARK: Annotations (pixel coordinates, top-left origin)

    public static Color NamedColor(string? name) => name?.ToLowerInvariant() switch
    {
        "yellow" => Color.FromRgb(0xFF, 0xCC, 0x00),
        "green" => Color.FromRgb(0x28, 0xCD, 0x41),
        "blue" => Color.FromRgb(0x00, 0x7A, 0xFF),
        "white" => Colors.White,
        "black" => Colors.Black,
        "orange" => Color.FromRgb(0xFF, 0x95, 0x00),
        "purple" => Color.FromRgb(0xAF, 0x52, 0xDE),
        _ => Color.FromRgb(0xFF, 0x3B, 0x30),
    };

    private readonly record struct Canvas(DrawingVisual Visual, DrawingContext Context);

    private static BitmapSource Render(int width, int height, Action<Canvas> draw, Action<ContainerVisual>? layers = null)
    {
        var root = new ContainerVisual();
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen()) draw(new Canvas(visual, dc));
        root.Children.Add(visual);
        layers?.Invoke(root);
        var target = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        target.Render(root);
        return Normalize(target);
    }

    /// Draws `draw` over a copy of `image`, with a soft shadow under what it draws.
    private static BitmapSource Annotate(BitmapSource image, double shadowBlur, double shadowOpacity, Action<DrawingContext, double> draw)
    {
        int w = image.PixelWidth, h = image.PixelHeight;
        return Render(w, h, c => c.Context.DrawImage(image, new Rect(0, 0, w, h)), root =>
        {
            var overlay = new DrawingVisual
            {
                Effect = new DropShadowEffect { ShadowDepth = 0, BlurRadius = shadowBlur, Color = Colors.Black, Opacity = shadowOpacity },
            };
            using (var dc = overlay.RenderOpen()) draw(dc, Math.Max(4, Math.Max(w, h) / 400.0));
            root.Children.Add(overlay);
        });
    }

    public static BitmapSource Arrow(BitmapSource image, Point a, Point b, Color color)
    {
        var line = Math.Max(4, Math.Max(image.PixelWidth, image.PixelHeight) / 400.0);
        return Annotate(image, line * 2, 0.35, (dc, _) =>
        {
            var brush = new SolidColorBrush(color);
            var angle = Math.Atan2(b.Y - a.Y, b.X - a.X);
            var head = line * 4.5;
            var shaftEnd = new Point(b.X - Math.Cos(angle) * head * 0.8, b.Y - Math.Sin(angle) * head * 0.8);
            var pen = new Pen(brush, line) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round };
            dc.DrawLine(pen, a, shaftEnd);
            var tip = new StreamGeometry();
            using (var g = tip.Open())
            {
                g.BeginFigure(b, isFilled: true, isClosed: true);
                g.LineTo(new Point(b.X - Math.Cos(angle - Math.PI / 7) * head, b.Y - Math.Sin(angle - Math.PI / 7) * head), true, false);
                g.LineTo(new Point(b.X - Math.Cos(angle + Math.PI / 7) * head, b.Y - Math.Sin(angle + Math.PI / 7) * head), true, false);
            }
            dc.DrawGeometry(brush, null, tip);
        });
    }

    /// A rounded label in `color` with white bold text, top-left corner at `origin`.
    public static BitmapSource Label(BitmapSource image, string text, Point origin, double fontSize, Color color)
    {
        fontSize = Math.Clamp(fontSize, 4, 2000);
        return Annotate(image, fontSize * 0.6, 0.3, (dc, _) =>
        {
            var typeface = new Typeface(new FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
            var formatted = new FormattedText(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, typeface, fontSize, Brushes.White, 1.0);
            var pad = fontSize * 0.45;
            var box = new Rect(origin.X, origin.Y, formatted.WidthIncludingTrailingWhitespace + pad * 2, formatted.Height + pad);
            dc.DrawRoundedRectangle(new SolidColorBrush(color), null, box, fontSize * 0.4, fontSize * 0.4);
            dc.DrawText(formatted, new Point(box.X + pad, box.Y + pad / 2));
        });
    }
}
