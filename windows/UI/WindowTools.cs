using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Interop;
using System.Windows.Media;
using static QuickSnap.Native;

namespace QuickSnap;

static class WindowTools
{
    /// `quicksnap --show-in-captures`: leave QuickSnap's windows visible to screen captures,
    /// for taking screenshots of the app itself (docs, automated tests).
    public static bool ShowInCaptures;

    /// Keeps a QuickSnap window out of screenshots and recordings, QuickSnap's own included.
    public static void ExcludeFromCapture(Window window)
    {
        if (ShowInCaptures) return;
        void Apply() => SetWindowDisplayAffinity(new WindowInteropHelper(window).Handle, WDA_EXCLUDEFROMCAPTURE);
        if (new WindowInteropHelper(window).Handle != 0) Apply();
        else window.SourceInitialized += (_, _) => Apply();
    }

    /// Brings a window in front of whatever app is active (QuickSnap usually isn't).
    public static void BringToFront(Window window)
    {
        if (window.WindowState == WindowState.Minimized) window.WindowState = WindowState.Normal;
        window.Show();
        window.Activate();
        SetForegroundWindow(new WindowInteropHelper(window).Handle);
    }

    /// An icon from Windows' icon font.
    public static TextBlock Glyph(string code, double size = 14, Brush? brush = null)
    {
        var t = new TextBlock
        {
            Text = code, FontSize = size, VerticalAlignment = VerticalAlignment.Center,
            FontFamily = (FontFamily)Application.Current.Resources["QS.Icons"],
        };
        if (brush != null) t.Foreground = brush;
        return t;
    }

    /// Shows `text` with its `backticked` parts in a code font.
    public static void SetMarkup(TextBlock block, string text)
    {
        block.Inlines.Clear();
        var parts = text.Split('`');
        for (var i = 0; i < parts.Length; i++)
        {
            if (parts[i].Length == 0) continue;
            // Odd parts sit between a pair of backticks (a lone trailing backtick stays as text).
            if (i % 2 == 1 && i < parts.Length - 1) block.Inlines.Add(new Run(parts[i]) { FontFamily = new FontFamily("Cascadia Mono, Consolas") });
            else block.Inlines.Add(new Run(i % 2 == 1 ? "`" + parts[i] : parts[i]));
        }
    }

    public static Brush Resource(string key) => (Brush)Application.Current.Resources[key];
}

/// The glyphs QuickSnap uses from Segoe Fluent Icons / Segoe MDL2 Assets.
static class Glyphs
{
    public const string Close = "", Check = "", CheckCircle = "", Warning = "", Error = "",
        Up = "", Undo = "", Back = "", Search = "", Clear = "", Folder = "",
        Settings = "", Camera = "", Record = "", Stop = "", Terminal = "", Person = "",
        OpenExternal = "", Chip = "", Power = "", Keyboard = "", Download = "", Sparkle = "";
}
