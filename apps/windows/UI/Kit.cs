using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace QuickSnap;

/// Small builders for the windows that are laid out in code (settings and setup).
static class Kit
{
    public static T With<T>(this T element, Action<T> configure)
    {
        configure(element);
        return element;
    }

    public static T Margin<T>(this T element, double left, double top, double right, double bottom) where T : FrameworkElement
    {
        element.Margin = new Thickness(left, top, right, bottom);
        return element;
    }

    public static T Dock<T>(this T element, Dock side) where T : UIElement
    {
        DockPanel.SetDock(element, side);
        return element;
    }

    public static T Column<T>(this T element, int column) where T : UIElement
    {
        Grid.SetColumn(element, column);
        return element;
    }

    /// `brush`: a "QS." color name; follows the light / dark setting.
    public static TextBlock Text(string text, double size = 13, FontWeight? weight = null, string? brush = null, bool wrap = false,
                                 TextAlignment align = TextAlignment.Left)
    {
        var block = new TextBlock
        {
            FontSize = size, FontWeight = weight ?? FontWeights.Normal, TextAlignment = align,
            TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap,
            TextTrimming = wrap ? TextTrimming.None : TextTrimming.CharacterEllipsis,
        };
        WindowTools.SetMarkup(block, text);
        if (brush != null) block.SetResourceReference(TextBlock.ForegroundProperty, brush);
        return block;
    }

    public static TextBlock Glyph(string code, double size, string brush)
    {
        var glyph = WindowTools.Glyph(code, size);
        glyph.SetResourceReference(TextBlock.ForegroundProperty, brush);
        return glyph;
    }

    public static StackPanel Row(params UIElement[] children)
    {
        var panel = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }

    public static StackPanel Stack(params UIElement[] children)
    {
        var panel = new StackPanel();
        foreach (var child in children) panel.Children.Add(child);
        return panel;
    }

    /// `left` at the left, `right` at the right, `middle` taking the room between them.
    public static DockPanel Bar(UIElement? left, UIElement? middle, params UIElement[] right)
    {
        var panel = new DockPanel { LastChildFill = true };
        if (left != null) panel.Children.Add(left.Dock(System.Windows.Controls.Dock.Left));
        foreach (var r in right.Reverse()) panel.Children.Add(r.Dock(System.Windows.Controls.Dock.Right));
        panel.Children.Add(middle ?? new Border());
        return panel;
    }

    /// A rounded panel, like a group of rows in Settings.
    public static Border Card(UIElement child, double radius = 8, double padding = 0, string back = "QS.Panel", string? stroke = "QS.PanelStroke")
    {
        var border = new Border { CornerRadius = new CornerRadius(radius), Padding = new Thickness(padding), Child = child };
        border.SetResourceReference(Border.BackgroundProperty, back);
        if (stroke != null)
        {
            border.SetResourceReference(Border.BorderBrushProperty, stroke);
            border.BorderThickness = new Thickness(1);
        }
        return border;
    }

    public static Border Divider(double leftInset = 0)
    {
        var line = new Border { Height = 1, Margin = new Thickness(leftInset, 0, 0, 0) };
        line.SetResourceReference(Border.BackgroundProperty, "QS.PanelStroke");
        return line;
    }

    public static Button Button(string title, Action onClick, bool isDefault = false, bool small = false)
    {
        var button = new Button
        {
            Content = title, IsDefault = isDefault, VerticalAlignment = VerticalAlignment.Center,
            Padding = small ? new Thickness(10, 3, 10, 3) : new Thickness(14, 5, 14, 5), FontSize = small ? 12 : 13,
        };
        // The accent look is how Windows marks the button Enter presses.
        if (isDefault && Application.Current.TryFindResource("AccentButtonStyle") is Style accent) button.Style = accent;
        button.Click += (_, _) => onClick();
        return button;
    }

    public static Button Link(string title, string url, double size = 13)
    {
        var link = new Button
        {
            Content = title, FontSize = size, VerticalAlignment = VerticalAlignment.Center,
            Style = (Style)Application.Current.Resources["QS.LinkButton"],
        };
        link.Click += (_, _) => Shell.OpenURL(url);
        return link;
    }

    /// A white glyph on a rounded colored tile, like the icons in Windows Settings.
    public static Border GlyphTile(string glyph, Color color, double size = 22)
    {
        var top = Color.FromRgb((byte)Math.Min(255, color.R + 28), (byte)Math.Min(255, color.G + 28), (byte)Math.Min(255, color.B + 28));
        return new Border
        {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.27),
            Background = new LinearGradientBrush(top, color, 90), VerticalAlignment = VerticalAlignment.Center,
            Child = WindowTools.Glyph(glyph, size * 0.52, Brushes.White).With(g => g.HorizontalAlignment = HorizontalAlignment.Center),
        };
    }

    /// The app icon.
    public static Image AppGlyph(double size) => new Image
    {
        Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center,
        Source = new BitmapImage(new Uri("pack://application:,,,/Resources/AppIcon.png")),
    }.With(i => RenderOptions.SetBitmapScalingMode(i, BitmapScalingMode.HighQuality));

    /// A line of monospaced text with a Copy button, for a command to paste.
    public static Border Command(string text)
    {
        var copy = Button("Copy", () => { }, small: true);
        copy.Click += async (_, _) =>
        {
            try { Clipboard.SetText(text); } catch { return; }
            copy.Content = "Copied";
            await Task.Delay(1500);
            copy.Content = "Copy";
        };
        var line = Text(text, 12).With(t =>
        {
            t.FontFamily = new FontFamily("Cascadia Mono, Consolas");
            t.VerticalAlignment = VerticalAlignment.Center;
            t.ToolTip = text;
        });
        return Card(Bar(null, line, copy), radius: 7, back: "QS.Code", stroke: null).With(b =>
        {
            b.Height = 32;
            b.Padding = new Thickness(10, 0, 5, 0);
        });
    }
}
