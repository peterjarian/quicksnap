using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace QuickSnap;

/// Drag to draw a crop rectangle, drag inside it to move, drag corners to resize.
/// Works in normalized (0...1, top-left origin) image coordinates.
sealed class CropWindow : Window
{
    private readonly CropCanvas canvas;

    /// `onDone` gets the chosen rectangle, or null when cancelled.
    public CropWindow(BitmapSource image, Action<RectD?> onDone)
    {
        Title = "Crop";
        Topmost = true;
        ShowInTaskbar = false;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        var work = SystemParameters.WorkArea;
        Width = work.Width * 0.75;
        Height = work.Height * 0.8;
        MinWidth = 420;
        MinHeight = 320;
        WindowTools.ExcludeFromCapture(this);

        canvas = new CropCanvas(image);
        var done = false;
        void Finish(RectD? rect)
        {
            if (done) return;
            done = true;
            Close();
            onDone(rect);
        }

        var hint = new TextBlock { Text = "Drag to select · drag corners to resize", VerticalAlignment = VerticalAlignment.Center };
        hint.SetResourceReference(TextBlock.ForegroundProperty, "QS.TextSecondary");
        var reset = new Button { Content = "Reset", Padding = new Thickness(14, 5, 14, 5), Margin = new Thickness(8, 0, 0, 0) };
        reset.Click += (_, _) => canvas.Selection = new RectD(0, 0, 1, 1);
        var cancel = new Button { Content = "Cancel", IsCancel = true, Padding = new Thickness(14, 5, 14, 5), Margin = new Thickness(8, 0, 0, 0) };
        cancel.Click += (_, _) => Finish(null);
        var crop = new Button { Content = "Crop", IsDefault = true, Padding = new Thickness(14, 5, 14, 5), Margin = new Thickness(8, 0, 0, 0) };
        crop.Click += (_, _) => Finish(canvas.Selection);

        var bar = new DockPanel { Margin = new Thickness(0, 12, 0, 0), LastChildFill = true };
        foreach (var button in new[] { crop, cancel, reset })
        {
            DockPanel.SetDock(button, Dock.Right);
            bar.Children.Add(button);
        }
        bar.Children.Add(hint);

        var layout = new DockPanel { Margin = new Thickness(16) };
        DockPanel.SetDock(bar, Dock.Bottom);
        layout.Children.Add(bar);
        layout.Children.Add(canvas);
        Content = layout;
        Closed += (_, _) => Finish(null);
    }
}

/// The image with the part outside the selection dimmed, and four corner handles.
sealed class CropCanvas : FrameworkElement
{
    private enum DragMode { None, New, Move, Corner }

    private readonly BitmapSource image;
    private RectD selection = new(0.05, 0.05, 0.9, 0.9);
    private DragMode mode;
    private int corner;
    private Point anchor;      // where a new selection started (normalized)
    private Point pressed;     // where the drag started (view)
    private RectD startRect;

    public CropCanvas(BitmapSource image)
    {
        this.image = image;
        ClipToBounds = true;
        RenderOptions.SetBitmapScalingMode(this, BitmapScalingMode.HighQuality);
    }

    public RectD Selection
    {
        get => selection;
        set { selection = value; InvalidateVisual(); }
    }

    /// Where the image sits inside this element, scaled to fit.
    private Rect Fitted()
    {
        double w = image.PixelWidth, h = image.PixelHeight;
        if (w <= 0 || h <= 0 || ActualWidth <= 0 || ActualHeight <= 0) return Rect.Empty;
        var s = Math.Min(ActualWidth / w, ActualHeight / h);
        return new Rect((ActualWidth - w * s) / 2, (ActualHeight - h * s) / 2, w * s, h * s);
    }

    private static Rect ViewRect(Rect fit, RectD r) =>
        new(fit.X + r.X * fit.Width, fit.Y + r.Y * fit.Height, r.W * fit.Width, r.H * fit.Height);

    private static Point[] Corners(Rect r) => [r.TopLeft, r.TopRight, r.BottomRight, r.BottomLeft];

    protected override void OnRender(DrawingContext dc)
    {
        // Something to hit everywhere, so a drag can start outside the image too.
        dc.DrawRectangle(Brushes.Transparent, null, new Rect(RenderSize));
        var fit = Fitted();
        if (fit.IsEmpty) return;
        dc.DrawImage(image, fit);
        var r = ViewRect(fit, selection);
        var dim = new GeometryGroup { FillRule = FillRule.EvenOdd };
        dim.Children.Add(new RectangleGeometry(fit));
        dim.Children.Add(new RectangleGeometry(r));
        dc.DrawGeometry(new SolidColorBrush(Color.FromArgb(140, 0, 0, 0)), null, dim);
        dc.DrawRectangle(null, new Pen(Brushes.White, 1.5), r);
        var shadow = new Pen(new SolidColorBrush(Color.FromArgb(90, 0, 0, 0)), 1);
        foreach (var c in Corners(r)) dc.DrawEllipse(Brushes.White, shadow, c, 6, 6);
    }

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        var fit = Fitted();
        if (fit.IsEmpty) return;
        pressed = e.GetPosition(this);
        startRect = selection;
        var r = ViewRect(fit, selection);
        var corners = Corners(r);
        var hit = Array.FindIndex(corners, c => (c - pressed).Length < 14);
        if (hit >= 0) { mode = DragMode.Corner; corner = hit; }
        else if (r.Contains(pressed)) mode = DragMode.Move;
        else { mode = DragMode.New; anchor = Normalize(pressed, fit); }
        CaptureMouse();
        Drag(pressed, fit);
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (mode == DragMode.None) return;
        var fit = Fitted();
        if (!fit.IsEmpty) Drag(e.GetPosition(this), fit);
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        mode = DragMode.None;
        ReleaseMouseCapture();
    }

    private static Point Normalize(Point p, Rect fit) =>
        new(Math.Clamp((p.X - fit.X) / fit.Width, 0, 1), Math.Clamp((p.Y - fit.Y) / fit.Height, 0, 1));

    private static RectD Between(Point a, Point b) =>
        new(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Abs(b.X - a.X), Math.Abs(b.Y - a.Y));

    private void Drag(Point location, Rect fit)
    {
        var p = Normalize(location, fit);
        switch (mode)
        {
            case DragMode.New:
                Selection = Between(anchor, p);
                break;
            case DragMode.Move:
                double dx = (location.X - pressed.X) / fit.Width, dy = (location.Y - pressed.Y) / fit.Height;
                Selection = startRect with
                {
                    X = Math.Clamp(startRect.X + dx, 0, 1 - startRect.W),
                    Y = Math.Clamp(startRect.Y + dy, 0, 1 - startRect.H),
                };
                break;
            case DragMode.Corner:
                // The opposite corner stays fixed.
                Point[] opposite =
                [
                    new(startRect.MaxX, startRect.MaxY), new(startRect.X, startRect.MaxY),
                    new(startRect.X, startRect.Y), new(startRect.MaxX, startRect.Y),
                ];
                Selection = Between(opposite[corner], p);
                break;
        }
    }
}
