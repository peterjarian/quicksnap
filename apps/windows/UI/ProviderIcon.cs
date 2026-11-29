using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using SharpVectors.Converters;
using SharpVectors.Renderers.Wpf;

namespace QuickSnap;

/// Provider icons: monochrome 16×16 SVGs from the registry, shipped in the ProviderIcons folder,
/// downloaded and cached for agents added to the registry after this build. UI thread only.
static class ProviderIcons
{
    private static readonly Dictionary<string, ImageSource> Images = [];
    private static readonly HashSet<string> Loading = [];
    public static event Action? Changed;

    private static string CacheDir => System.IO.Path.Combine(ACPRegistry.SupportDir, "ProviderIcons");

    /// `id` is a registry id; `remote` is the registry's icon URL, if any.
    public static ImageSource? Image(string id, string? remote = null)
    {
        if (Images.TryGetValue(id, out var known)) return known;
        if (!ACPInstaller.IsSafeComponent(id)) return null; // ids become file names below
        var bundled = System.IO.Path.Combine(AppContext.BaseDirectory, "ProviderIcons", $"{id}.svg");
        var cached = System.IO.Path.Combine(CacheDir, $"{id}.svg");
        foreach (var path in new[] { bundled, cached })
        {
            try
            {
                if (File.Exists(path) && Make(File.ReadAllBytes(path)) is { } img) return Images[id] = img;
            }
            catch { }
        }
        if (remote != null && remote.StartsWith("https://", StringComparison.OrdinalIgnoreCase) && Loading.Add(id)) _ = Fetch(id, remote, cached);
        return null;
    }

    private static async Task Fetch(string id, string remote, string cached)
    {
        try
        {
            var data = await ACPRegistry.Http.GetByteArrayAsync(remote);
            if (data.Length > 512 * 1024 || Make(data) is not { } img) return;
            try
            {
                Directory.CreateDirectory(CacheDir);
                File.WriteAllBytes(cached, data);
            }
            catch { }
            Images[id] = img;
            Changed?.Invoke();
        }
        catch { }
        finally
        {
            Loading.Remove(id); // a failed fetch is retried the next time the icon is drawn
        }
    }

    private static ImageSource? Make(byte[] data)
    {
        try
        {
            var settings = new WpfDrawingSettings { IncludeRuntime = false, TextAsGeometry = true };
            using var reader = new FileSvgReader(settings);
            using var stream = new MemoryStream(data);
            if (reader.Read(stream) is not { } drawing) return null;
            var image = new DrawingImage(drawing);
            image.Freeze();
            return image;
        }
        catch { return null; }
    }
}

/// A provider's registry icon on a rounded tile, like an app icon in a list.
/// Registry icons are single-color by spec, so the provider's brand color is applied here.
sealed class ProviderIconTile : Grid
{
    private AIProvider? provider;

    public ProviderIconTile(AIProvider? provider = null, double size = 36)
    {
        Width = Height = size;
        this.provider = provider;
        Loaded += (_, _) => { ProviderIcons.Changed += Build; Theme.Changed += Build; Build(); };
        Unloaded += (_, _) => { ProviderIcons.Changed -= Build; Theme.Changed -= Build; };
        Build();
    }

    public AIProvider? Provider
    {
        get => provider;
        set { provider = value; Build(); }
    }

    private void Build()
    {
        Children.Clear();
        if (provider is not { } p) return;
        var size = Width;
        var brand = ProviderBrand.Paint(p.IconID);
        var ink = brand?.Style ?? WindowTools.Resource("QS.Text");
        Children.Add(new Border
        {
            CornerRadius = new CornerRadius(size * 0.27),
            Background = brand != null ? Theme.Brush(Theme.WithOpacity(brand.Tint, 0.16)) : WindowTools.Resource("QS.Hover"),
            BorderBrush = brand != null ? Theme.Brush(Theme.WithOpacity(brand.Tint, 0.22)) : WindowTools.Resource("QS.PanelStroke"),
            BorderThickness = new Thickness(1),
        });
        if (ProviderIcons.Image(p.IconID, p.AcpAgent?.Icon) is { } image)
        {
            // The icon's shape, filled with the brand color.
            Children.Add(new Rectangle
            {
                Width = size * 0.56, Height = size * 0.56, Fill = ink,
                OpacityMask = new ImageBrush(image) { Stretch = Stretch.Uniform },
            });
        }
        else
        {
            Children.Add(new TextBlock
            {
                Text = p.Name[..1].ToUpperInvariant(), FontSize = size * 0.45, FontWeight = FontWeights.SemiBold, Foreground = ink,
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            });
        }
    }
}

/// Brand colors for the logos. Only providers whose brand has a clear color are listed;
/// black-and-white brands (OpenAI, Cursor, GitHub, xAI, Block…) use the system text color.
static class ProviderBrand
{
    /// `Tint`: solid color for the tile background and border.
    public sealed record Ink(Color Tint, Color[] Colors)
    {
        public Brush Style
        {
            get
            {
                if (Colors.Length <= 1) return Theme.Brush(Tint);
                var brush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 1) };
                for (var i = 0; i < Colors.Length; i++) brush.GradientStops.Add(new GradientStop(Colors[i], i / (Colors.Length - 1.0)));
                brush.Freeze();
                return brush;
            }
        }
    }

    private static Color Hex(uint v) => Color.FromRgb((byte)(v >> 16), (byte)(v >> 8), (byte)v);

    private static Ink One(uint v) => new(Hex(v), [Hex(v)]);

    private static readonly Dictionary<string, Ink> Table = new()
    {
        ["claude-acp"] = One(0xD97757),                                                              // Anthropic / Claude
        ["gemini"] = new Ink(Hex(0x4796E3), [Hex(0x4796E3), Hex(0x9177C7), Hex(0xCA6673)]),        // Gemini sparkle
        ["antigravity-acp"] = One(0x4285F4),                                                         // Google
        ["mistral-vibe"] = new Ink(Hex(0xFA520F), [Hex(0xFFD800), Hex(0xFA520F), Hex(0xE10500)]),  // Mistral
        ["qwen-code"] = One(0x615CED),                                                               // Qwen
        ["kiro"] = One(0x9046FF),                                                                    // Kiro
        ["kilo"] = One(0xE8C400),                                                                    // Kilo Code yellow (darkened to read on light)
        ["bob"] = One(0x0F62FE),                                                                     // IBM
        ["cortex-code"] = One(0x29B5E8),                                                             // Snowflake
    };

    public static Ink? Paint(string iconID) => Table.GetValueOrDefault(iconID);
}
