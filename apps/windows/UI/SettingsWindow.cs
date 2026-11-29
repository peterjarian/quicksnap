using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Media;
using Microsoft.Win32;
using static QuickSnap.Kit;

namespace QuickSnap;

sealed class SettingsWindow : Window
{
    private const string Custom = "__custom__";

    private readonly Settings settings = Settings.Shared;
    private readonly AIStatus ai = AIStatus.Shared;
    /// The user picked "Other…"; a model outside the suggestions also counts as custom.
    private bool wantsCustomModel;
    private bool updating;

    private readonly ComboBox trigger = new() { MinWidth = 200 };
    private readonly TextBlock triggerFooter = Text("", 11, brush: "QS.TextSecondary", wrap: true);
    private readonly ProviderIconTile providerIcon = new(null, 22);
    private readonly TextBlock providerName = Text("", brush: "QS.TextSecondary");
    private readonly ComboBox model = new() { MinWidth = 200 };
    private readonly TextBox customModel = new() { Margin = new Thickness(12, 0, 12, 10) };
    private readonly Border status = new() { MinHeight = 36, Padding = new Thickness(12, 8, 12, 8) };
    private readonly TextBlock aiFooter = Text("", 11, brush: "QS.TextSecondary", wrap: true);
    private readonly CheckBox login = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly Button folder = new() { Padding = new Thickness(10, 4, 10, 4), VerticalAlignment = VerticalAlignment.Center };

    public SettingsWindow()
    {
        Title = "QuickSnap Settings";
        Width = 520;
        SizeToContent = SizeToContent.Height;
        ResizeMode = ResizeMode.CanMinimize;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontSize = 13;
        WindowTools.ExcludeFromCapture(this);

        foreach (var mode in TriggerModes.All) trigger.Items.Add(new ComboBoxItem { Content = mode.Title(), Tag = mode });
        trigger.SelectionChanged += (_, _) =>
        {
            if (!updating && trigger.SelectedItem is ComboBoxItem { Tag: TriggerMode mode }) settings.Trigger = mode;
        };
        model.SelectionChanged += (_, _) =>
        {
            if (updating || model.SelectedItem is not ComboBoxItem { Tag: string id }) return;
            wantsCustomModel = id == Custom;
            if (id != Custom) settings.Model = id;
            Refresh();
        };
        customModel.TextChanged += (_, _) => { if (!updating) settings.Model = customModel.Text.Trim(); };
        login.Click += (_, _) =>
        {
            LoginItem.Enabled = login.IsChecked == true;
            login.IsChecked = LoginItem.Enabled;
        };
        folder.Click += (_, _) => ShowFolderMenu();

        static UIElement Line(UIElement icon, string title, UIElement trailing) =>
            new Border
            {
                Padding = new Thickness(12, 9, 12, 9),
                Child = Bar(Row(icon, Text(title).With(t => t.VerticalAlignment = VerticalAlignment.Center).Margin(10, 0, 0, 0)), null, trailing),
            };
        static UIElement Section(string title, UIElement rows, UIElement? footer = null)
        {
            var section = Stack(Text(title, 12, FontWeights.SemiBold, "QS.TextSecondary").Margin(4, 0, 0, 6), Card(rows));
            if (footer != null) section.Children.Add(new Border { Child = footer, Margin = new Thickness(4, 6, 4, 0) });
            return section.Margin(0, 18, 0, 0);
        }

        var header = Bar(AppGlyph(52), Stack(
            Text("QuickSnap", 20, FontWeights.SemiBold),
            Text($"Version {Program.Version}", 13, brush: "QS.TextSecondary").Margin(0, 3, 0, 0)).Margin(14, 0, 0, 0)
            .With(s => s.VerticalAlignment = VerticalAlignment.Center));

        var change = Button("Change…", () => { wantsCustomModel = false; App.Controller?.ShowProviderSetup(null); }, small: true);
        var provider = new Border
        {
            Padding = new Thickness(12, 9, 12, 9),
            Child = Bar(Row(providerIcon, Text("Provider").With(t => t.VerticalAlignment = VerticalAlignment.Center).Margin(10, 0, 0, 0)), null,
                        providerName.With(t => t.VerticalAlignment = VerticalAlignment.Center).Margin(0, 0, 10, 0), change),
        };

        Content = new Border
        {
            Padding = new Thickness(22, 20, 22, 24),
            Child = Stack(
                header,
                Section("Capture",
                    Line(GlyphTile(Glyphs.Keyboard, Color.FromRgb(0x7A, 0x7A, 0x80)), "Shortcut", trigger),
                    triggerFooter),
                Section("AI edits",
                    Stack(provider, Divider(44),
                          Line(GlyphTile(Glyphs.Chip, Color.FromRgb(0x58, 0x56, 0xD6)), "Model", model),
                          customModel, Divider(44), status),
                    aiFooter),
                Section("General",
                    Stack(Line(GlyphTile(Glyphs.Power, Color.FromRgb(0x2E, 0xB3, 0x52)), "Open at login", login), Divider(44),
                          Line(GlyphTile(Glyphs.Folder, Color.FromRgb(0x1E, 0x7B, 0xF0)), "Save captures to", folder)))),
        };

        settings.Changed += RefreshSoon;
        ai.Changed += Refresh;
        Closed += (_, _) =>
        {
            settings.Changed -= RefreshSoon;
            ai.Changed -= Refresh;
        };
        Loaded += (_, _) => ai.Refresh(full: true);
        Refresh();
    }

    private void RefreshSoon() => App.OnUI(Refresh);

    private bool IsCustomModel => wantsCustomModel || !settings.Provider.SuggestedModels.Any(m => m.ID == settings.Model);

    private void Refresh()
    {
        updating = true;
        try
        {
            var p = settings.Provider;
            trigger.SelectedIndex = Array.IndexOf(TriggerModes.All, settings.Trigger);
            triggerFooter.Text = $"Tap {settings.Trigger.Short()} for a screenshot. Hold them for a second to start recording, then tap again to stop.";

            if (providerIcon.Provider != p) providerIcon.Provider = p;
            providerName.Text = p.Name;

            var custom = IsCustomModel;
            model.Items.Clear();
            foreach (var (id, label) in p.SuggestedModels) model.Items.Add(new ComboBoxItem { Content = label, Tag = id });
            model.Items.Add(new Separator());
            model.Items.Add(new ComboBoxItem { Content = "Other…", Tag = Custom });
            var wanted = custom ? Custom : settings.Model;
            model.SelectedItem = model.Items.OfType<ComboBoxItem>().FirstOrDefault(i => (string)i.Tag == wanted);
            customModel.Visibility = custom ? Visibility.Visible : Visibility.Collapsed;
            if (!customModel.IsKeyboardFocused && customModel.Text != settings.Model) customModel.Text = settings.Model;

            aiFooter.Text = p.IsACP
                ? $"QuickSnap runs {p.Name} over the Agent Client Protocol with your own account. It edits with QuickSnap's own tools (exact text detection, blur, crop, arrows…), so a small, fast model is plenty."
                : $"QuickSnap runs the {p.Name} you're already signed into. No API key needed. It edits with QuickSnap's own tools (exact text detection, blur, crop, arrows…), so a small, fast model is plenty.";

            status.Child = StatusRow(p);
            login.IsChecked = LoginItem.Enabled;
            folder.Content = Path.GetFileName(settings.CapturesFolder.TrimEnd('\\', '/')) + "  ▾";
            folder.ToolTip = settings.CapturesFolder;
        }
        finally
        {
            updating = false;
        }
    }

    // MARK: AI

    /// Always a single row of the same height, so switching providers doesn't make the window jump.
    private UIElement StatusRow(AIProvider p)
    {
        UIElement Line(string? glyph, string color, string title, string? detail, params UIElement[] buttons)
        {
            FrameworkElement icon = glyph == null ? new Spinner { Width = 14, Height = 14 } : Glyph(glyph, 15, color);
            var words = Stack(Text(title, 13, FontWeights.SemiBold));
            if (!string.IsNullOrWhiteSpace(detail)) words.Children.Add(Text(detail, 11, brush: "QS.TextSecondary").With(t => t.ToolTip = detail));
            return Bar(new Border { Width = 22, Child = icon, VerticalAlignment = VerticalAlignment.Center }, words.Margin(8, 0, 8, 0),
                       [.. buttons.Select((b, i) => (UIElement)((FrameworkElement)b).Margin(i == 0 ? 0 : 6, 0, 0, 0))]);
        }

        switch (ai.Current)
        {
            case AIStatus.State.Ready ready:
                var detail = string.Join(" · ", new[] { ready.Version, Shell.Tilde(ready.Path) }.Where(s => s.Length > 0));
                return settings.PathOverride.Length > 0
                    ? Line(Glyphs.CheckCircle, "QS.Green", "Ready", detail, Button("Use Default", () => SetPath(""), small: true))
                    : Line(Glyphs.CheckCircle, "QS.Green", "Ready", detail);
            case AIStatus.State.Missing when p.IsACP:
                return Line(Glyphs.Warning, "QS.Orange", $"{p.Name} isn't set up", "AI edits are off until it is.",
                            Button("Set Up…", () => App.Controller?.ShowProviderSetup(p), small: true));
            case AIStatus.State.Missing:
                Button? how = null;
                how = Button("How to Install…", () => ShowInstallHelp(p, how!), small: true);
                return Line(Glyphs.Warning, "QS.Orange", $"{p.Name} isn't installed", "AI edits are off until it is.", how);
            case AIStatus.State.BadPath bad:
                return Line(Glyphs.Error, "QS.Red", $"{p.Name} isn't at this path", Shell.Tilde(bad.Path),
                            Button("Locate…", () => { if (LocateBinary(p, this)) ai.Refresh(full: true); }, small: true),
                            Button("Use Default", () => SetPath(""), small: true));
            case AIStatus.State.Broken broken:
                return Line(Glyphs.Warning, "QS.Orange", $"Found {p.BinaryName}, but it didn't start", broken.Message,
                            Button("Check Again", () => ai.Refresh(full: true), small: true));
            default:
                return Line(null, "QS.TextSecondary", $"Looking for {p.Name}…", null);
        }
    }

    private void ShowInstallHelp(AIProvider p, UIElement anchor)
    {
        var popup = new Popup { PlacementTarget = anchor, Placement = PlacementMode.Bottom, StaysOpen = false, AllowsTransparency = true };
        var content = Stack(
            Text($"Install {p.Name}", 14, FontWeights.SemiBold),
            Text($"Paste this in PowerShell, then run `{p.BinaryName}` once to sign in.", 13, brush: "QS.TextSecondary", wrap: true).Margin(0, 8, 0, 12),
            Command(p.InstallCommand),
            Bar(Link("Install guide", p.InstallURL), null,
                Button("Locate…", () => { popup.IsOpen = false; if (LocateBinary(p, this)) ai.Refresh(full: true); }, small: true),
                Button("Check Again", () => { popup.IsOpen = false; ai.Refresh(full: true); }, small: true).Margin(6, 0, 0, 0))
                .Margin(0, 12, 0, 0));
        popup.Child = Card(content, radius: 10, padding: 16, back: "QS.Card", stroke: "QS.CardStroke").With(b =>
        {
            b.Width = 400;
            b.Margin = new Thickness(8);
            b.SetResourceReference(TextElement.ForegroundProperty, "QS.Text");
        });
        popup.IsOpen = true;
    }

    private void SetPath(string path)
    {
        settings.PathOverride = path;
        ai.Refresh(full: true);
    }

    /// Asks for the provider's program and saves it as the custom path. False if cancelled.
    public static bool LocateBinary(AIProvider p, Window owner)
    {
        var local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "bin");
        var dialog = new OpenFileDialog
        {
            Title = $"Choose the {p.BinaryName} program",
            Filter = "Programs (*.exe;*.cmd;*.bat)|*.exe;*.cmd;*.bat|All files (*.*)|*.*",
            CheckFileExists = true,
        };
        if (Directory.Exists(local)) dialog.InitialDirectory = local;
        if (dialog.ShowDialog(owner) != true) return false;
        Settings.Shared.SetPathOverride(dialog.FileName, p);
        return true;
    }

    // MARK: General

    private void ShowFolderMenu()
    {
        var menu = new ContextMenu { PlacementTarget = folder, Placement = PlacementMode.Bottom };
        void Add(string title, Action action)
        {
            var item = new MenuItem { Header = title };
            item.Click += (_, _) => action();
            menu.Items.Add(item);
        }
        Add("Show in File Explorer", () => Shell.Open(settings.CapturesFolder));
        Add("Choose Folder…", ChooseCapturesFolder);
        if (!settings.UsesDefaultCapturesFolder)
        {
            menu.Items.Add(new Separator());
            Add("Use Default (Pictures\\QuickSnap)", () => settings.CapturesPath = null);
        }
        menu.IsOpen = true;
    }

    private void ChooseCapturesFolder()
    {
        var dialog = new OpenFolderDialog
        {
            Title = "Choose where QuickSnap saves screenshots and recordings",
            InitialDirectory = settings.CapturesFolder,
        };
        if (dialog.ShowDialog(this) == true) settings.CapturesPath = dialog.FolderName;
    }
}

/// Starting QuickSnap when the user signs in to Windows (a per-user Run entry).
static class LoginItem
{
    private const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run", Name = "QuickSnap";

    public static bool Enabled
    {
        get
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(Key);
                return key?.GetValue(Name) is string value
                    && value.Trim('"').Equals(Environment.ProcessPath, StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }
        set
        {
            try
            {
                using var key = Registry.CurrentUser.CreateSubKey(Key);
                if (value && Environment.ProcessPath is { } path) key.SetValue(Name, $"\"{path}\"");
                else key.DeleteValue(Name, throwOnMissingValue: false);
            }
            catch { }
        }
    }
}
