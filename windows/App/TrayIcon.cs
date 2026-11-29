using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace QuickSnap;

/// QuickSnap's icon in the notification area, and the menu it opens.
///
/// Talks to the shell directly (Shell_NotifyIcon) instead of through Windows Forms' NotifyIcon,
/// so the app doesn't have to ship Windows Forms.
sealed class TrayIcon : IDisposable
{
    private const uint CallbackMessage = Native.WM_APP + 1;

    /// Sent to every top-level window when Explorer (re)starts; the icon has to be added again then.
    private static readonly uint TaskbarCreated = Native.RegisterWindowMessage("TaskbarCreated");

    private readonly Func<IEnumerable<Control>> items;
    // A hidden top-level window (not message-only, which misses TaskbarCreated) for the shell's callbacks.
    private readonly HwndSource window = new(new HwndSourceParameters("QuickSnap tray") { Width = 0, Height = 0, WindowStyle = 0 });
    private nint icon;
    private Window? menuOwner;
    private bool recording, disposed;

    /// `items`: the menu's entries, asked for each time it opens.
    public TrayIcon(Func<IEnumerable<Control>> items)
    {
        this.items = items;
        window.AddHook(WndProc);
        Theme.Changed += Redraw;
        icon = BrandIcon.Tray(recording, Theme.TaskbarIsDark);
        Notify(Native.NIM_ADD);
    }

    /// Called when the notification from ShowNotification is clicked.
    public Action? NotificationClicked;

    /// A notification from the icon (a toast on Windows 10 and 11).
    public void ShowNotification(string title, string text)
    {
        if (!disposed) Notify(Native.NIM_MODIFY, title, text);
    }

    public bool Recording
    {
        set { if (recording != value) { recording = value; Redraw(); } }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Theme.Changed -= Redraw;
        Notify(Native.NIM_DELETE);
        window.RemoveHook(WndProc);
        window.Dispose();
        Native.DestroyIcon(icon);
    }

    private void Redraw()
    {
        if (disposed) return;
        var old = icon;
        icon = BrandIcon.Tray(recording, Theme.TaskbarIsDark);
        Notify(Native.NIM_MODIFY);
        Native.DestroyIcon(old);
    }

    private bool Notify(uint message, string? title = null, string? text = null)
    {
        var data = new Native.NOTIFYICONDATAW
        {
            Size = Marshal.SizeOf<Native.NOTIFYICONDATAW>(),
            Window = window.Handle,
            Id = 1,
            Flags = Native.NIF_MESSAGE | Native.NIF_ICON | Native.NIF_TIP,
            CallbackMessage = CallbackMessage,
            Icon = icon,
            Tip = "QuickSnap",
            Info = text ?? "",
            InfoTitle = title ?? "",
        };
        if (text != null)
        {
            data.Flags |= Native.NIF_INFO;
            // NIIF_USER without a balloon icon shows the tray icon itself.
            data.InfoFlags = Native.NIIF_USER | Native.NIIF_LARGE_ICON;
        }
        return Native.Shell_NotifyIcon(message, ref data);
    }

    private nint WndProc(nint hwnd, int msg, nint wParam, nint lParam, ref bool handled)
    {
        if (msg == CallbackMessage)
        {
            // Without NIM_SETVERSION, lParam is the mouse message itself.
            var mouse = (int)(lParam & 0xFFFF);
            if (mouse is Native.WM_LBUTTONUP or Native.WM_RBUTTONUP) ShowMenu();
            else if (mouse == Native.NIN_BALLOONUSERCLICK) NotificationClicked?.Invoke();
            handled = true;
        }
        else if (msg == TaskbarCreated && TaskbarCreated != 0 && !disposed)
        {
            Notify(Native.NIM_ADD);
        }
        return 0;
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
            Background = Brushes.Transparent, Left = -10000, Top = -10000, ShowActivated = true,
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
    private const int Size = 32;

    /// A new icon handle; the caller destroys it.
    public static nint Tray(bool recording, bool onDark)
    {
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            if (recording) DrawRecording(dc, Size);
            else DrawMark(dc, Size, onDark ? Colors.White : Colors.Black);
        }
        var rendered = new RenderTargetBitmap(Size, Size, 96, 96, PixelFormats.Pbgra32);
        rendered.Render(visual);
        // Icons take straight (not premultiplied) alpha.
        var pixels = new byte[Size * Size * 4];
        new FormatConvertedBitmap(rendered, PixelFormats.Bgra32, null, 0).CopyPixels(pixels, Size * 4, 0);
        return CreateIcon(pixels, Size);
    }

    private static nint CreateIcon(byte[] bgra, int size)
    {
        var header = new Native.BITMAPINFOHEADER
        {
            Size = Marshal.SizeOf<Native.BITMAPINFOHEADER>(), Width = size, Height = -size, // top-down
            Planes = 1, BitCount = 32,
        };
        var color = Native.CreateDIBSection(0, ref header, 0, out var bits, 0, 0);
        if (color == 0) return 0;
        Marshal.Copy(bgra, 0, bits, bgra.Length);
        // The alpha channel does the masking; the AND mask just has to be there, all zeros.
        var mask = Native.CreateBitmap(size, size, 1, 1, new byte[(size + 15) / 16 * 2 * size]);
        try
        {
            var info = new Native.ICONINFO { IsIcon = 1, Mask = mask, Color = color };
            return Native.CreateIconIndirect(ref info);
        }
        finally
        {
            Native.DeleteObject(color);
            Native.DeleteObject(mask);
        }
    }

    private static void DrawRecording(DrawingContext dc, double size)
    {
        var red = new SolidColorBrush(Theme.Red);
        var center = new Point(size / 2, size / 2);
        dc.DrawEllipse(null, new Pen(red, size * 0.09), center, size * 0.42, size * 0.42);
        dc.DrawEllipse(red, null, center, size * 0.25, size * 0.25);
    }

    /// Drawn on an 18-unit grid, like the macOS menu bar icon.
    private static void DrawMark(DrawingContext dc, double size, Color color)
    {
        dc.PushTransform(new ScaleTransform(size / 18, size / 18));
        var brush = new SolidColorBrush(color);
        var pen = new Pen(brush, 1.6) { StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round };

        // Viewfinder corners.
        const double lo = 1.75, hi = 18 - 1.75, arm = 4.5, radius = 2.25;
        foreach (var (x, y, dx, dy) in new[] { (lo, lo, 1.0, 1.0), (hi, lo, -1.0, 1.0), (hi, hi, -1.0, -1.0), (lo, hi, 1.0, -1.0) })
        {
            var corner = new StreamGeometry();
            using (var g = corner.Open())
            {
                g.BeginFigure(new Point(x, y + dy * arm), isFilled: false, isClosed: false);
                g.LineTo(new Point(x, y + dy * radius), true, false);
                g.BezierTo(new Point(x, y + dy * radius * 0.45), new Point(x + dx * radius * 0.45, y), new Point(x + dx * radius, y), true, false);
                g.LineTo(new Point(x + dx * arm, y), true, false);
            }
            dc.DrawGeometry(null, pen, corner);
        }

        // Flash burst: four long and four short spikes from a solid core.
        const double c = 9;
        for (var i = 0; i < 8; i++)
        {
            var a = Math.PI / 2 + 0.05 + i * Math.PI / 4;
            double len = i % 2 == 0 ? 5.6 : 3.3, w = i % 2 == 0 ? 0.95 : 0.75;
            double dx = Math.Cos(a), dy = Math.Sin(a);
            var spike = new StreamGeometry();
            using (var g = spike.Open())
            {
                g.BeginFigure(new Point(c - dy * w, c + dx * w), isFilled: true, isClosed: true);
                g.LineTo(new Point(c + dx * len, c + dy * len), false, false);
                g.LineTo(new Point(c + dy * w, c - dx * w), false, false);
            }
            dc.DrawGeometry(brush, null, spike);
        }
        dc.DrawEllipse(brush, null, new Point(c, c), 1.6, 1.6);
        dc.Pop();
    }
}
