using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Media.Imaging;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.FaceAnalysis;
using Windows.Media.Ocr;

namespace QuickSnap;

/// Finding text and faces on this PC, with the recognizers built into Windows.
static class Vision
{
    public sealed class VisionError(string message) : Exception(message);

    private static SoftwareBitmap Bitmap(BitmapSource image, double scale = 1)
    {
        var source = scale < 1 ? ImageOps.Scale(image, scale) : image;
        return SoftwareBitmap.CreateCopyFromBuffer(ImageOps.Pixels(source).AsBuffer(), BitmapPixelFormat.Bgra8,
                                                   source.PixelWidth, source.PixelHeight, BitmapAlphaMode.Premultiplied);
    }

    private static OcrEngine Engine() =>
        OcrEngine.TryCreateFromUserProfileLanguages()
        ?? OcrEngine.AvailableRecognizerLanguages.Select(OcrEngine.TryCreateFromLanguage).FirstOrDefault(e => e != null)
        ?? throw new VisionError("Windows has no text recognition language installed, so text can't be found. "
                                 + "Use regions instead, and tell the user to add a language with OCR in Windows Settings.");

    /// One recognized line: its text, and where each word of it sits (pixels of the image).
    private sealed record Line(string Text, List<(int Start, int End, RectD Box)> Words);

    private static List<Line> Lines(BitmapSource image)
    {
        // Larger images than the recognizer takes are read scaled down, and the boxes scaled back.
        var max = (double)OcrEngine.MaxImageDimension;
        var scale = Math.Min(1, max / Math.Max(image.PixelWidth, image.PixelHeight));
        using var bitmap = Bitmap(image, scale);
        var result = VideoOps.Wait(async () => await Engine().RecognizeAsync(bitmap));
        // For tilted text Windows reports boxes as if the image had been turned upright first;
        // turn them back (clockwise by the text's angle, around the center) to where they really are.
        var angle = (result.TextAngle ?? 0) * Math.PI / 180;
        double cx = bitmap.PixelWidth / 2.0, cy = bitmap.PixelHeight / 2.0;
        RectD Placed(Windows.Foundation.Rect r)
        {
            if (Math.Abs(angle) < 1e-4) return new RectD(r.X, r.Y, r.Width, r.Height);
            double minX = double.MaxValue, minY = double.MaxValue, maxX = double.MinValue, maxY = double.MinValue;
            foreach (var (x, y) in new[] { (r.Left, r.Top), (r.Right, r.Top), (r.Right, r.Bottom), (r.Left, r.Bottom) })
            {
                double dx = x - cx, dy = y - cy;
                double px = cx + dx * Math.Cos(angle) - dy * Math.Sin(angle), py = cy + dx * Math.Sin(angle) + dy * Math.Cos(angle);
                (minX, minY, maxX, maxY) = (Math.Min(minX, px), Math.Min(minY, py), Math.Max(maxX, px), Math.Max(maxY, py));
            }
            return new RectD(minX, minY, maxX - minX, maxY - minY);
        }
        var lines = new List<Line>();
        foreach (var line in result.Lines)
        {
            var text = new StringBuilder();
            var words = new List<(int, int, RectD)>();
            foreach (var word in line.Words)
            {
                if (text.Length > 0) text.Append(' ');
                words.Add((text.Length, text.Length + word.Text.Length, Placed(word.BoundingRect).Scaled(1 / scale)));
                text.Append(word.Text);
            }
            if (words.Count > 0) lines.Add(new Line(text.ToString(), words));
        }
        return lines;
    }

    /// On-device OCR. With `query` / `pattern`, returns boxes (pixels of `image`) around the
    /// words that hold each match; without, one box per line of text.
    public static List<(string Text, RectD Box)> Recognize(BitmapSource image, string? query, string? pattern)
    {
        Regex? regex = null;
        if (pattern != null)
        {
            try { regex = new Regex(pattern, RegexOptions.IgnoreCase, TimeSpan.FromSeconds(2)); }
            catch (ArgumentException e) { throw new VisionError($"Invalid pattern: {e.Message}"); }
        }
        var q = query?.Trim();
        var found = new List<(string, RectD)>();
        foreach (var line in Lines(image))
        {
            var ranges = new List<(int Start, int End)>();
            if (regex != null)
            {
                try
                {
                    foreach (Match m in regex.Matches(line.Text)) if (m.Length > 0) ranges.Add((m.Index, m.Index + m.Length));
                }
                catch (RegexMatchTimeoutException)
                {
                    throw new VisionError("That pattern takes too long to match. Use a simpler one.");
                }
            }
            else if (!string.IsNullOrEmpty(q))
            {
                for (var from = 0; from < line.Text.Length;)
                {
                    var i = line.Text.IndexOf(q, from, StringComparison.CurrentCultureIgnoreCase);
                    if (i < 0) break;
                    ranges.Add((i, i + q.Length));
                    from = i + q.Length;
                }
            }
            else
            {
                ranges.Add((0, line.Text.Length));
            }
            foreach (var (start, end) in ranges)
            {
                RectD? box = null;
                foreach (var (ws, we, wb) in line.Words)
                    if (ws < end && we > start) box = box?.Union(wb) ?? wb;
                if (box is { } b) found.Add((line.Text[start..end], b));
            }
        }
        return found;
    }

    /// Face boxes, in pixels of `image`.
    public static List<RectD> Faces(BitmapSource image)
    {
        if (!FaceDetector.IsSupported) throw new VisionError("Face detection isn't available on this PC. Use regions instead.");
        using var bgra = Bitmap(image);
        var format = FaceDetector.GetSupportedBitmapPixelFormats().Contains(BitmapPixelFormat.Gray8)
            ? BitmapPixelFormat.Gray8 : BitmapPixelFormat.Nv12;
        using var gray = SoftwareBitmap.Convert(bgra, format);
        var faces = VideoOps.Wait(async () =>
        {
            var detector = await FaceDetector.CreateAsync();
            return await detector.DetectFacesAsync(gray);
        });
        return [.. faces.Select(f => new RectD(f.FaceBox.X, f.FaceBox.Y, f.FaceBox.Width, f.FaceBox.Height))];
    }
}
