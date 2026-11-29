using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Interop;
using Forms = System.Windows.Forms;

namespace QuickSnap;

/// QuickSnap's icon in the notification area, and the menu it opens.
sealed class TrayIcon : IDisposable
{
    private readonly Forms.NotifyIcon icon = new() { Text = "QuickSnap" };
    private readonly Func<IEnumerable<Control>> items;
    private Window? menuOwner;
    private bool recording;

    /// `items`: the menu's entries, asked for each time it opens.
    public TrayIcon(Func<IEnumerable<Control>> items)
    {
        this.items = items;
        icon.MouseUp += (_, e) =>
        {
            if (e.Button is Forms.MouseButtons.Left or Forms.MouseButtons.Right) ShowMenu();
        };
        Theme.Changed += Redraw;
        Redraw();
        icon.Visible = true;
    }

    public bool Recording
    {
        set { if (recording != value) { recording = value; Redraw(); } }
    }

    public void Dispose()
    {
        Theme.Changed -= Redraw;
        icon.Visible = false;
        icon.Dispose();
    }

    private void Redraw()
    {
        var old = icon.Icon;
        icon.Icon = BrandIcon.Tray(recording, Theme.TaskbarIsDark);
        if (old != null)
        {
            Native.DestroyIcon(old.Handle);
            old.Dispose();
        }
    }

    private void ShowMenu()
    {
        var menu = new ContextMenu { Placement = PlacementMode.MousePoint };
        foreach (var item in items()) menu.Items.Add(item);
        // A menu only closes on a click elsewhere if a window of ours is the active one, so an
        // invisible window stands in for the duration.
        menuOwner ??= new Window
        {
            Width = 0, Height = 0, WindowStyle = WindowStyle.None, ShowInTaskbar = false, AllowsTransparency = true,
            Background = System.Windows.Media.Brushes.Transparent, Left = -10000, Top = -10000, ShowActivated = true,
        };
        menuOwner.Show();
        Native.SetForegroundWindow(new WindowInteropHelper(menuOwner).Handle);
        menu.Closed += (_, _) => menuOwner.Hide();
        menu.IsOpen = true;
    }

    public static MenuItem Item(string title, Action action, string? glyph = null, bool enabled = true)
    {
        var item = new MenuItem { Header = title, IsEnabled = enabled };
        if (glyph != null) item.Icon = WindowTools.Glyph(glyph, 14);
        item.Click += (_, _) => action();
        return item;
    }
}

/// The app's mark (viewfinder corners around a flash burst) for the notification area.
/// Mirrors the app icon, simplified so it stays crisp at 16 pixels.
static class BrandIcon
{
    public static Icon Tray(bool recording, bool onDark)
    {
        const int size = 32;
        using var bitmap = new Bitmap(size, size, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.Clear(Color.Transparent);
            if (recording) DrawRecording(g, size);
            else DrawMark(g, size, onDark ? Color.White : Color.Black);
        }
        return Icon.FromHandle(bitmap.GetHicon());
    }

    private static void DrawRecording(Graphics g, float size)
    {
        using var red = new SolidBrush(Color.FromArgb(0xFF, 0x45, 0x3A));
        using var ring = new Pen(Color.FromArgb(0xFF, 0x45, 0x3A), size * 0.09f);
        g.DrawEllipse(ring, size * 0.08f, size * 0.08f, size * 0.84f, size * 0.84f);
        g.FillEllipse(red, size * 0.25f, size * 0.25f, size * 0.5f, size * 0.5f);
    }

    /// Drawn on an 18-unit grid, like the macOS menu bar icon.
    private static void DrawMark(Graphics g, float size, Color color)
    {
        g.ScaleTransform(size / 18f, size / 18f);
        using var pen = new Pen(color, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
        using var brush = new SolidBrush(color);

        // Viewfinder corners.
        const float lo = 1.75f, hi = 18 - 1.75f, arm = 4.5f, radius = 2.25f;
        foreach (var (x, y, dx, dy) in new[] { (lo, lo, 1f, 1f), (hi, lo, -1f, 1f), (hi, hi, -1f, -1f), (lo, hi, 1f, -1f) })
        {
            using var corner = new GraphicsPath();
            corner.AddLine(x, y + dy * arm, x, y + dy * radius);
            corner.AddBezier(x, y + dy * radius, x, y + dy * radius * 0.45f, x + dx * radius * 0.45f, y, x + dx * radius, y);
            corner.AddLine(x + dx * radius, y, x + dx * arm, y);
            g.DrawPath(pen, corner);
        }

        // Flash burst: four long and four short spikes from a solid core.
        const float c = 9f;
        for (var i = 0; i < 8; i++)
        {
            var a = Math.PI / 2 + 0.05 + i * Math.PI / 4;
            float len = i % 2 == 0 ? 5.6f : 3.3f, w = i % 2 == 0 ? 0.95f : 0.75f;
            float dx = (float)Math.Cos(a), dy = (float)Math.Sin(a);
            g.FillPolygon(brush, [new PointF(c - dy * w, c + dx * w), new PointF(c + dx * len, c + dy * len), new PointF(c + dy * w, c - dx * w)]);
        }
        g.FillEllipse(brush, c - 1.6f, c - 1.6f, 3.2f, 3.2f);
    }
}
