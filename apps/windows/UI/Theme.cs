using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace QuickSnap;

/// QuickSnap's own colors (the "QS." resources), kept in step with Windows' light / dark setting.
static class Theme
{
    /// Whether apps are dark, and whether the taskbar is (they're separate settings).
    public static bool IsDark { get; private set; }
    public static bool TaskbarIsDark { get; private set; } = true;
    public static event Action? Changed;

    public static readonly Color Red = Color.FromRgb(0xFF, 0x45, 0x3A);
    public static readonly Color Green = Color.FromRgb(0x30, 0xD1, 0x58);
    public static readonly Color Orange = Color.FromRgb(0xFF, 0x9F, 0x0A);

    public static void Start(Application app)
    {
        Read();
        Apply(app.Resources);
        SystemEvents.UserPreferenceChanged += (_, e) =>
        {
            if (e.Category != UserPreferenceCategory.General) return;
            App.OnUI(() =>
            {
                Read();
                Apply(app.Resources);
                Changed?.Invoke();
            });
        };
    }

    private static void Read()
    {
        IsDark = Setting("AppsUseLightTheme") == 0;
        TaskbarIsDark = Setting("SystemUsesLightTheme") != 1;
    }

    private static int? Setting(string name)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue(name) as int?;
        }
        catch { return null; }
    }

    public static Color Accent
    {
        get
        {
            try { return SystemParameters.WindowGlassColor is { A: > 0 } c ? Color.FromRgb(c.R, c.G, c.B) : Color.FromRgb(0x00, 0x78, 0xD4); }
            catch { return Color.FromRgb(0x00, 0x78, 0xD4); }
        }
    }

    /// The text color at `opacity`: white on dark, black on light.
    public static Color Primary(double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), IsDark ? (byte)255 : (byte)0, IsDark ? (byte)255 : (byte)0, IsDark ? (byte)255 : (byte)0);

    public static SolidColorBrush Brush(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    public static Color WithOpacity(Color color, double opacity) =>
        Color.FromArgb((byte)Math.Round(opacity * 255), color.R, color.G, color.B);

    private static void Apply(ResourceDictionary r)
    {
        var accent = Accent;
        r["QS.Text"] = Brush(Primary(IsDark ? 0.95 : 0.9));
        r["QS.TextSecondary"] = Brush(Primary(0.6));
        r["QS.TextTertiary"] = Brush(Primary(0.4));
        // The popup's card and pill: close to opaque, since nothing behind them is blurred.
        r["QS.Card"] = Brush(IsDark ? Color.FromArgb(0xF7, 0x2A, 0x2A, 0x2C) : Color.FromArgb(0xF9, 0xF4, 0xF4, 0xF5));
        r["QS.CardStroke"] = Brush(IsDark ? Color.FromArgb(0x30, 0xFF, 0xFF, 0xFF) : Color.FromArgb(0x26, 0x00, 0x00, 0x00));
        r["QS.Field"] = Brush(IsDark ? Color.FromArgb(0x8C, 0x16, 0x16, 0x18) : Color.FromArgb(0xB3, 0xFF, 0xFF, 0xFF));
        r["QS.FieldStroke"] = Brush(Primary(0.08));
        r["QS.FieldStrokeFocused"] = Brush(Primary(0.18));
        r["QS.Hover"] = Brush(Primary(0.07));
        r["QS.Panel"] = Brush(Primary(0.04));
        r["QS.PanelStroke"] = Brush(Primary(0.08));
        r["QS.Track"] = Brush(Primary(0.15));
        r["QS.Code"] = Brush(Primary(IsDark ? 0.10 : 0.06));
        r["QS.Accent"] = Brush(accent);
        r["QS.AccentSoft"] = Brush(WithOpacity(accent, 0.16));
        r["QS.Red"] = Brush(Red);
        r["QS.Green"] = Brush(Green);
        r["QS.Orange"] = Brush(Orange);
        r["QS.OrangeSoft"] = Brush(WithOpacity(Orange, 0.14));
        r["QS.GreenSoft"] = Brush(WithOpacity(Green, 0.14));
    }
}
