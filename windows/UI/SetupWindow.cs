using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using static QuickSnap.Kit;

namespace QuickSnap;

/// First run, in one window: Welcome → AI setup (choose, install, connect, done).
/// Opened again later from Settings or the tray, it starts at the AI setup.
sealed class SetupWindow : Window
{
    private enum Page { Welcome, Choose, Connect, Done }

    private readonly ProviderSetupModel model;
    private readonly Action onFinish;
    private readonly Settings settings = Settings.Shared;
    private bool welcome;
    private Page? shown;
    // Parts of the current page that change without the page being rebuilt.
    private StackPanel? rows;
    private ScrollViewer? scroller;
    private Button? continueButton, useButton, clearButton;
    private Spinner? registrySpinner;
    private Border? stepsHost, statusHost;
    private FrameworkElement? selectedRow;
    private string? shownStatus;

    public SetupWindow(ProviderSetupModel model, bool showWelcome, Action onFinish)
    {
        this.model = model;
        this.onFinish = onFinish;
        welcome = showWelcome;
        Title = showWelcome ? "Welcome to QuickSnap" : "Set Up AI Edits";
        Width = 600;
        Height = 660;
        ResizeMode = ResizeMode.CanMinimize;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontSize = 13;
        WindowTools.ExcludeFromCapture(this);

        model.Changed += Render;
        ACPRegistry.Changed += RegistryChanged;
        Closed += (_, _) =>
        {
            model.Changed -= Render;
            ACPRegistry.Changed -= RegistryChanged;
            model.Cancel();
        };
        Loaded += (_, _) =>
        {
            model.RefreshInstalled(ACPRegistry.Agents);
            ACPRegistry.Refresh();
        };
        Render();
    }

    private void RegistryChanged() => App.OnUI(Render);

    private void Render()
    {
        var page = welcome ? Page.Welcome : model.CurrentStep switch
        {
            ProviderSetupModel.Step.Choose => Page.Choose,
            ProviderSetupModel.Step.Connect => Page.Connect,
            _ => Page.Done,
        };
        if (page != shown)
        {
            shown = page;
            shownStatus = null;
            var content = page switch
            {
                Page.Welcome => WelcomePage(),
                Page.Choose => ChoosePage(),
                Page.Connect => ConnectPage(),
                _ => DonePage(),
            };
            Content = content;
            content.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(0.2)));
        }
        switch (page)
        {
            case Page.Choose: UpdateChoose(); break;
            case Page.Connect: UpdateConnect(); break;
        }
    }

    private static DockPanel PageLayout(UIElement footer, UIElement body)
    {
        var layout = new DockPanel();
        layout.Children.Add(Stack(Divider(), new Border { Padding = new Thickness(22, 14, 22, 14), Child = footer }).Dock(Dock.Bottom));
        layout.Children.Add(body);
        return layout;
    }

    // MARK: Welcome

    private FrameworkElement WelcomePage()
    {
        static UIElement Feature(string glyph, Color color, string title, string detail) =>
            Bar(GlyphTile(glyph, color, 36).With(t => t.VerticalAlignment = VerticalAlignment.Top),
                Stack(Text(title, 14, FontWeights.SemiBold), Text(detail, 13, brush: "QS.TextSecondary", wrap: true)).Margin(14, 0, 0, 0))
                .Margin(0, 0, 0, 18);

        var start = Button("Get Started", () =>
        {
            settings.WelcomeSeen = true;
            welcome = false;
            Title = "Set Up AI Edits";
            Render();
        }, isDefault: true).With(b =>
        {
            b.Width = 220;
            b.Height = 36;
            b.FontSize = 14;
            b.FontWeight = FontWeights.SemiBold;
            b.HorizontalAlignment = HorizontalAlignment.Center;
        });
        var features = Stack(
            Feature(Glyphs.Camera, Color.FromRgb(0x1E, 0x7B, 0xF0), $"Tap {settings.Trigger.Chord()} to capture",
                    "A screenshot of the screen you're on, saved and copied to your clipboard."),
            Feature(Glyphs.Record, Color.FromRgb(0xE5, 0x3B, 0x30), "Hold to record",
                    "Keep holding for a second. Recording continues hands-free; tap again to stop."),
            Feature(Glyphs.Sparkle, Color.FromRgb(0x9A, 0x4D, 0xDB), "Edit with a sentence",
                    "“Blur the email addresses”, “trim the first 2 seconds”. Your own AI agent does it."));
        features.MaxWidth = 440;

        var page = new DockPanel { Margin = new Thickness(40, 0, 40, 0) };
        page.Children.Add(Stack(start, Text("Takes about a minute.", 11, brush: "QS.TextSecondary", align: TextAlignment.Center).Margin(0, 10, 0, 28))
            .Dock(Dock.Bottom));
        page.Children.Add(Stack(
            AppGlyph(112).With(i => i.HorizontalAlignment = HorizontalAlignment.Center),
            Text("Welcome to QuickSnap", 30, FontWeights.Bold, align: TextAlignment.Center).Margin(0, 20, 0, 0),
            Text("Screenshots and recordings you can edit with a sentence.", 16, brush: "QS.TextSecondary", wrap: true, align: TextAlignment.Center)
                .Margin(0, 6, 0, 34),
            features).With(s => s.VerticalAlignment = VerticalAlignment.Center));
        return page;
    }

    // MARK: Step 1: choose

    private FrameworkElement ChoosePage()
    {
        var search = new TextBox { Style = (Style)Application.Current.Resources["QS.PlainTextBox"], Text = model.Query };
        var hint = Text("Search Claude, Codex, Gemini, Copilot…", 14, brush: "QS.TextTertiary")
            .With(t => { t.IsHitTestVisible = false; t.VerticalAlignment = VerticalAlignment.Center; t.Margin = new Thickness(2, 0, 0, 0); });
        hint.Visibility = model.Query.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        search.TextChanged += (_, _) =>
        {
            hint.Visibility = search.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            model.Query = search.Text;
            // While searching, the best match is the selection, so Enter picks it.
            if (model.Query.Length > 0) model.Selection = model.Options(ACPRegistry.Agents).FirstOrDefault();
        };
        search.PreviewKeyDown += (_, e) =>
        {
            if (e.Key is not (Key.Down or Key.Up)) return;
            e.Handled = true;
            Move(e.Key == Key.Down ? 1 : -1);
        };
        registrySpinner = new Spinner { ToolTip = "Updating the registry…", Margin = new Thickness(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
        clearButton = new Button { Style = (Style)Application.Current.Resources["QS.IconButton"], Content = Glyphs.Clear, Width = 22, Height = 22 };
        clearButton.Click += (_, _) => { search.Text = ""; search.Focus(); };
        var field = new Grid();
        field.Children.Add(hint);
        field.Children.Add(search);
        var searchBox = Card(Bar(Glyph(Glyphs.Search, 13, "QS.TextSecondary").Margin(0, 0, 8, 0), field, registrySpinner, clearButton),
                             radius: 9, back: "QS.Hover").With(b =>
        {
            b.Height = 34;
            b.Padding = new Thickness(10, 0, 6, 0);
        });

        var header = Stack(
            Bar(AppGlyph(46), Stack(
                Text("Choose an AI agent", 20, FontWeights.SemiBold),
                Text("QuickSnap hands AI edits to an agent you already use, with your own account. You can change this later in Settings.",
                     13, brush: "QS.TextSecondary", wrap: true).Margin(0, 3, 0, 0)).Margin(14, 0, 0, 0)),
            searchBox.Margin(0, 16, 0, 0)).Margin(22, 22, 22, 14);

        rows = new StackPanel { Margin = new Thickness(12, 10, 12, 10) };
        scroller = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = rows, Focusable = false };

        continueButton = Button("Continue", model.Connect, isDefault: true);
        var footer = Bar(
            Button("Skip for Now", () => { settings.ProviderSetupDone = true; onFinish(); }),
            null,
            Link("About the ACP Registry", "https://agentclientprotocol.com/get-started/registry").Margin(0, 0, 14, 0),
            continueButton);

        var body = new DockPanel();
        body.Children.Add(Stack(header, Divider()).Dock(Dock.Top));
        body.Children.Add(scroller);
        search.Loaded += (_, _) => search.Focus();
        return PageLayout(footer, body);
    }

    private void Move(int delta)
    {
        var flat = model.Options(ACPRegistry.Agents);
        if (flat.Count == 0) return;
        var i = model.Selection is { } s ? flat.IndexOf(s) : -1;
        if (i < 0) i = delta > 0 ? -1 : flat.Count;
        model.Selection = flat[Math.Clamp(i + delta, 0, flat.Count - 1)];
        selectedRow?.BringIntoView();
    }

    private void UpdateChoose()
    {
        if (rows == null) return;
        var flat = model.Options(ACPRegistry.Agents);
        rows.Children.Clear();
        selectedRow = null;
        foreach (var p in flat)
        {
            var row = ProviderRow(p, model.Selection == p, model.Installed.Contains(p));
            if (model.Selection == p) selectedRow = row;
            rows.Children.Add(row);
        }
        if (flat.Count == 0)
        {
            rows.Children.Add(Stack(
                Glyph(Glyphs.Search, 26, "QS.TextTertiary").With(g => g.HorizontalAlignment = HorizontalAlignment.Center),
                Text($"No agents match “{model.Query}”", 13, brush: "QS.TextSecondary", align: TextAlignment.Center).Margin(0, 8, 0, 0))
                .Margin(0, 80, 0, 0));
        }
        continueButton!.IsEnabled = model.Selection is { } selection && flat.Contains(selection);
        clearButton!.Visibility = model.Query.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        registrySpinner!.Visibility = ACPRegistry.Refreshing ? Visibility.Visible : Visibility.Collapsed;
    }

    private FrameworkElement ProviderRow(AIProvider p, bool selected, bool installed)
    {
        var agent = p.AcpAgent;
        var title = Row(Text(p.Name, 13, FontWeights.SemiBold));
        if (agent != null) title.Children.Add(Text(agent.Version, 11, brush: "QS.TextTertiary").Margin(6, 2, 0, 0));
        if (installed)
        {
            title.Children.Add(Card(Text("Installed", 10, FontWeights.SemiBold, "QS.Green"), radius: 8, back: "QS.GreenSoft", stroke: null)
                .With(b => { b.Padding = new Thickness(5, 1, 5, 1); b.Margin = new Thickness(6, 0, 0, 0); b.VerticalAlignment = VerticalAlignment.Center; }));
        }
        var kind = agent == null ? "CLI" : agent.RunMethod?.Label ?? "";
        var check = Glyph(Glyphs.CheckCircle, 16, "QS.Accent").Margin(10, 0, 0, 0);
        check.Opacity = selected ? 1 : 0;
        var row = new Border
        {
            CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 8, 10, 8), Margin = new Thickness(0, 0, 0, 2),
            Cursor = Cursors.Hand,
            Child = Bar(
                new ProviderIconTile(p, 36),
                Stack(title, Text(agent?.Description ?? ProviderSetupModel.BuiltInDescription(p), 13, brush: "QS.TextSecondary")).Margin(12, 0, 8, 0),
                Text(kind, 11, brush: "QS.TextTertiary").With(t => t.VerticalAlignment = VerticalAlignment.Center),
                check),
        };
        row.Background = Brushes.Transparent; // hit-testable everywhere
        if (selected) row.SetResourceReference(Border.BackgroundProperty, "QS.AccentSoft");
        row.MouseEnter += (_, _) => { if (!selected) row.SetResourceReference(Border.BackgroundProperty, "QS.Hover"); };
        row.MouseLeave += (_, _) => { if (!selected) row.Background = Brushes.Transparent; };
        row.MouseLeftButtonDown += (_, e) =>
        {
            var twice = e.ClickCount == 2;
            model.Selection = p;
            if (twice) model.Connect();
        };
        return row;
    }

    // MARK: Step 2: connect

    private FrameworkElement ConnectPage()
    {
        var p = model.Selection ?? AIProvider.Claude;
        var agent = p.AcpAgent;
        stepsHost = new Border { HorizontalAlignment = HorizontalAlignment.Center };
        var back = new Button
        {
            Style = (Style)Application.Current.Resources["QS.IconButton"], Content = Glyphs.Back, ToolTip = "All agents",
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top,
        };
        back.Click += (_, _) => model.Back();
        var top = new Grid { Margin = new Thickness(18, 18, 18, 0) };
        top.Children.Add(stepsHost);
        top.Children.Add(back);

        var description = agent?.Description ?? ProviderSetupModel.BuiltInDescription(p);
        var about = Text(description, 13, brush: "QS.TextSecondary", wrap: true, align: TextAlignment.Center).With(t => t.MaxWidth = 420);
        var intro = Stack(
            new ProviderIconTile(p, 80).With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
            Text(p.Name, 26, FontWeights.SemiBold, align: TextAlignment.Center).Margin(0, 10, 0, 0),
            about.Margin(0, 8, 0, 0));
        if (agent != null) intro.Children.Add(Meta(agent).Margin(0, 8, 0, 0));

        statusHost = new Border { Margin = new Thickness(30, 24, 30, 0) };
        var body = Stack(intro.Margin(30, 6, 30, 0), statusHost);
        body.VerticalAlignment = VerticalAlignment.Center;

        useButton = Button($"Use {p.Name}", model.Complete, isDefault: true);
        var layout = PageLayout(Bar(Button("Back", model.Back), null, useButton), body);
        layout.Children.Insert(0, top.Dock(Dock.Top));
        aboutText = about;
        return layout;
    }

    private TextBlock? aboutText;

    private static StackPanel Meta(ACPAgent a)
    {
        var row = Row(Text($"v{a.Version}", 11, brush: "QS.TextSecondary"));
        void Dot() => row.Children.Add(Text("·", 11, brush: "QS.TextSecondary").Margin(6, 0, 6, 0));
        if (a.Authors?.FirstOrDefault() is { } by) { Dot(); row.Children.Add(Text(by, 11, brush: "QS.TextSecondary").With(t => t.MaxWidth = 200)); }
        if (a.License is { } license) { Dot(); row.Children.Add(Text(license, 11, brush: "QS.TextSecondary").With(t => t.MaxWidth = 140)); }
        if (a.Homepage is { } url) { Dot(); row.Children.Add(Link("Website", url, 11)); }
        row.HorizontalAlignment = HorizontalAlignment.Center;
        return row;
    }

    private void UpdateConnect()
    {
        if (statusHost == null || stepsHost == null) return;
        var p = model.Selection ?? AIProvider.Claude;
        stepsHost.Child = Steps(model.Progress);
        useButton!.IsEnabled = model.IsReady;
        if (aboutText != null && p.AcpAgent == null)
        {
            // Claude Code or Codex without their CLI: say that QuickSnap brings its own copy.
            WindowTools.SetMarkup(aboutText, model.Effective?.IsACP == true
                ? $"There's no {p.BinaryName} CLI on this PC, so QuickSnap sets up its own copy. It uses your {(p == AIProvider.Claude ? "Claude" : "ChatGPT")} account."
                : ProviderSetupModel.BuiltInDescription(p));
        }
        // The card is rebuilt when what it says changes, not for every percent of a download.
        var key = model.CurrentPhase is ProviderSetupModel.Phase.Installing ? "installing"
            : model.Fetch is { } fetching ? $"fetching|{fetching.KnownTotal != null}"
            : $"{model.CurrentPhase}|{model.Effective}|{model.Models.Count}";
        if (key == shownStatus && model.CurrentPhase is ProviderSetupModel.Phase.Installing installing)
        {
            if (progressBar != null && installing.Fraction is { } f) { progressBar.IsIndeterminate = false; progressBar.Value = f; }
            return;
        }
        if (key == shownStatus && model.Fetch is { } fetch)
        {
            if (progressBar != null) progressBar.Value = FetchFraction(fetch);
            if (fetchDetail != null) fetchDetail.Text = FetchDetail(fetch);
            return;
        }
        if (key == shownStatus) return;
        shownStatus = key;
        statusHost.Child = Card(StatusCard(p), radius: 12, padding: 16);
    }

    private ProgressBar? progressBar;
    private TextBlock? fetchDetail;

    private static double FetchFraction(ProviderSetupModel.FetchProgress f) =>
        f.KnownTotal is { } total ? Math.Min((double)f.Done / Math.Max(total, 1), 0.99) : 0;

    private static string FetchDetail(ProviderSetupModel.FetchProgress f)
    {
        static string Size(long n) => n >= 1_000_000_000 ? $"{n / 1e9:0.0} GB" : $"{n / 1e6:0.0} MB";
        var amount = f.KnownTotal is { } total ? $"{Size(f.Done)} of {Size(total)}" : $"{Size(f.Done)} so far";
        // The amount on a line of its own, so the card doesn't change height as the numbers grow.
        return $"It runs with npx, which downloads it once, on the first start.\n{amount}";
    }

    private UIElement StatusCard(AIProvider p)
    {
        var agent = p.AcpAgent;
        var card = new StackPanel();
        void Add(UIElement element, double top = 14) => card.Children.Add(new Border { Child = element, Margin = new Thickness(0, card.Children.Count == 0 ? 0 : top, 0, 0) });
        UIElement Trailing(params UIElement[] buttons) => Bar(null, null, [.. buttons.Select((b, i) => (UIElement)((FrameworkElement)b).Margin(i == 0 ? 0 : 8, 0, 0, 0))]);

        switch (model.CurrentPhase)
        {
            case ProviderSetupModel.Phase.Connecting when model.Fetch is { } fetch:
                Add(StatusRow(StatusKind.Working, $"Downloading {p.Name}…", FetchDetail(fetch), t => fetchDetail = t));
                progressBar = new ProgressBar { Minimum = 0, Maximum = 1, Height = 4, IsIndeterminate = fetch.KnownTotal == null, Value = FetchFraction(fetch) };
                Add(progressBar);
                break;

            case ProviderSetupModel.Phase.Idle or ProviderSetupModel.Phase.Connecting:
                var running = agent ?? model.Effective?.AcpAgent;
                var detail = running == null ? $"Checking the {p.BinaryName} CLI." : "Starting the agent and checking your sign-in.";
                Add(StatusRow(StatusKind.Working, $"Connecting to {p.Name}…", detail));
                break;

            case ProviderSetupModel.Phase.Installing installing:
                var checksum = (agent ?? model.Effective?.AcpAgent)?.RunMethod is ACPAgent.Method.Binary { Target.Sha256: not null };
                Add(StatusRow(StatusKind.Working, $"Downloading {p.Name}…",
                              checksum ? "Into QuickSnap's own folder, checked against the registry's checksum." : "Into QuickSnap's own folder."));
                progressBar = new ProgressBar { Minimum = 0, Maximum = 1, Height = 4, IsIndeterminate = installing.Fraction == null, Value = installing.Fraction ?? 0 };
                Add(progressBar);
                break;

            case ProviderSetupModel.Phase.Ready ready when model.Effective?.IsACP == false:
                // Only `--version` was checked: say what we know, and how to sign in if needed.
                Add(StatusRow(StatusKind.Done, $"Found {p.Name}",
                              ready.Detail + $"\nQuickSnap uses the account you're signed into there. Not signed in yet? Run `{p.BinaryName}` in a terminal once."));
                break;

            case ProviderSetupModel.Phase.Ready ready:
                Add(StatusRow(StatusKind.Done, $"{p.Name} is ready", ready.Detail));
                if ((model.Effective ?? p).IsACP) Add(ModelPicker());
                break;

            case ProviderSetupModel.Phase.NeedsAuth auth:
                Add(StatusRow(StatusKind.Attention, $"Sign in to {p.Name}", $"QuickSnap uses your own {p.Name} account. Pick how to sign in:"));
                foreach (var m in auth.Methods) Add(SignInButton(m), top: card.Children.Count == 1 ? 14 : 8);
                break;

            case ProviderSetupModel.Phase.SigningIn signing:
                Add(StatusRow(signing.Terminal ? StatusKind.Attention : StatusKind.Working,
                              signing.Terminal ? "Finish signing in in the terminal window" : $"Signing in with {signing.Method}…",
                              signing.Terminal ? "When it says you're signed in, come back here." : "Continue in your browser. QuickSnap waits here."));
                Add(Trailing(Button(signing.Terminal ? "Check Again" : "Cancel", model.Retry)));
                break;

            case ProviderSetupModel.Phase.MissingCLI:
                Add(StatusRow(StatusKind.Attention, $"{p.Name} isn't installed", $"Paste this in PowerShell, then run `{p.BinaryName}` once to sign in."));
                Add(Command(p.InstallCommand));
                Add(Bar(Link("Install guide", p.InstallURL), null, Button("Check Again", model.Retry)));
                break;

            case ProviderSetupModel.Phase.MissingRunner missing:
                var node = missing.Runner == "npx";
                Add(StatusRow(StatusKind.Attention, $"{p.Name} needs {(node ? "Node.js" : "uv")}",
                              $"It runs with `{missing.Runner}`, which isn't installed. Install {(node ? "Node.js" : "uv")}, then check again."));
                Add(Command(node ? "winget install OpenJS.NodeJS.LTS" : "winget install astral-sh.uv"));
                Add(Bar(Link(node ? "nodejs.org" : "uv docs", node ? "https://nodejs.org" : "https://docs.astral.sh/uv/"), null,
                        Button("Check Again", model.Retry)));
                break;

            case ProviderSetupModel.Phase.Failed failed:
                Add(StatusRow(StatusKind.Failed, $"Couldn't connect to {p.Name}", failed.Message));
                Add(Trailing(Button("Try Again", model.Retry)));
                break;

            case ProviderSetupModel.Phase.BadPath bad:
                Add(StatusRow(StatusKind.Failed, $"{p.Name} isn't at the path set in Settings", Shell.Tilde(bad.Path)));
                Add(Trailing(
                    Button("Locate…", () => { if (SettingsWindow.LocateBinary(p, this)) model.Retry(); }),
                    Button("Use Default", () => { settings.SetPathOverride("", p); model.Retry(); })));
                break;

            case ProviderSetupModel.Phase.InstallFailed failed:
                Add(StatusRow(StatusKind.Failed, $"Couldn't download {p.Name}", failed.Message));
                Add(Trailing(Button("Try Again", model.Retry)));
                break;
        }
        return card;
    }

    private UIElement SignInButton(ACPSession.AuthMethod m)
    {
        var words = Stack(Text(m.Name, 13, FontWeights.SemiBold));
        if (!string.IsNullOrEmpty(m.Description))
            words.Children.Add(Text(m.Description, 11, brush: "QS.TextSecondary", wrap: true).With(t => t.MaxHeight = 32));
        var content = Card(Bar(Glyph(m.Type == "terminal" ? Glyphs.Terminal : Glyphs.Person, 15, "QS.Text"), words.Margin(10, 0, 10, 0),
                               Glyph(Glyphs.OpenExternal, 12, "QS.TextTertiary")),
                           radius: 8, back: "QS.Hover", stroke: null).With(b => b.Padding = new Thickness(12, 8, 12, 8));
        var button = new Button { Style = (Style)Application.Current.Resources["QS.BareButton"], Content = content, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        button.RenderTransform = null; // no grow-on-hover for a full-width row
        button.Click += (_, _) => model.SignIn(m);
        return button;
    }

    private UIElement ModelPicker()
    {
        var picker = new ComboBox { MinWidth = 180, VerticalAlignment = VerticalAlignment.Center, IsEnabled = model.Models.Count > 0 };
        picker.Items.Add(new ComboBoxItem { Content = "Agent default", Tag = "" });
        foreach (var m in model.Models) picker.Items.Add(new ComboBoxItem { Content = m.Name, Tag = m.Id });
        picker.SelectedIndex = Math.Max(0, picker.Items.Cast<ComboBoxItem>().ToList().FindIndex(i => (string)i.Tag == model.Model));
        picker.SelectionChanged += (_, _) => { if (picker.SelectedItem is ComboBoxItem { Tag: string id }) model.Model = id; };
        return Bar(Row(Glyph(Glyphs.Chip, 14, "QS.TextSecondary").With(g => g.Width = 22), Text("Model").With(t => t.VerticalAlignment = VerticalAlignment.Center)),
                   null, picker);
    }

    private enum StatusKind { Working, Done, Attention, Failed }

    /// `detailText`: hands over the detail line, for a card that updates it in place.
    private static UIElement StatusRow(StatusKind kind, string title, string detail, Action<TextBlock>? detailText = null)
    {
        FrameworkElement icon = kind switch
        {
            StatusKind.Working => new Spinner(),
            StatusKind.Done => Glyph(Glyphs.CheckCircle, 17, "QS.Green"),
            StatusKind.Attention => Glyph(Glyphs.Person, 17, "QS.Orange"),
            _ => Glyph(Glyphs.Error, 17, "QS.Red"),
        };
        icon.VerticalAlignment = VerticalAlignment.Top;
        icon.Margin = new Thickness(0, 2, 0, 0);
        return Bar(new Border { Width = 22, Child = icon }.With(b => icon.HorizontalAlignment = HorizontalAlignment.Left),
                   Stack(Text(title, 14, FontWeights.SemiBold, wrap: true),
                         Text(detail, 13, brush: "QS.TextSecondary", wrap: true).Margin(0, 3, 0, 0).With(t => detailText?.Invoke(t))).Margin(10, 0, 0, 0));
    }

    // MARK: Step indicator

    /// Choose → Install → Connect → Done, as dots joined by lines.
    private static UIElement Steps((int Current, int Completed) progress)
    {
        string[] titles = ["Choose", "Install", "Connect", "Done"];
        var row = new StackPanel { Orientation = Orientation.Horizontal };
        for (var i = 0; i < titles.Length; i++)
        {
            var dot = new Grid { Width = 16, Height = 16, HorizontalAlignment = HorizontalAlignment.Center };
            var circle = new Ellipse();
            circle.SetResourceReference(Shape.FillProperty, i < progress.Completed ? "QS.Accent" : i == progress.Current ? "QS.AccentSoft" : "QS.FieldStroke");
            dot.Children.Add(circle);
            if (i < progress.Completed)
                dot.Children.Add(WindowTools.Glyph(Glyphs.Check, 8, Brushes.White).With(g => g.HorizontalAlignment = HorizontalAlignment.Center));
            else if (i == progress.Current)
                dot.Children.Add(new Ellipse { Width = 6, Height = 6 }.With(e => e.SetResourceReference(Shape.FillProperty, "QS.Accent")));
            row.Children.Add(Stack(dot, Text(titles[i], 10, i == progress.Current ? FontWeights.SemiBold : FontWeights.Normal,
                                             i <= progress.Current ? "QS.Text" : "QS.TextSecondary", align: TextAlignment.Center).Margin(0, 5, 0, 0))
                .With(s => s.Width = 58));
            if (i < titles.Length - 1)
            {
                var line = new Rectangle { Width = 34, Height = 1.5, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 7, 0, 0) };
                line.SetResourceReference(Shape.FillProperty, i < progress.Completed ? "QS.Accent" : "QS.Track");
                row.Children.Add(line);
            }
        }
        return row;
    }

    // MARK: Step 3: done

    private FrameworkElement DonePage()
    {
        var p = model.Selection ?? settings.Provider;
        var badge = new Grid { Width = 34, Height = 34, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, -10, -10) };
        badge.Children.Add(new Ellipse { Fill = Brushes.White, Margin = new Thickness(4) });
        badge.Children.Add(Glyph(Glyphs.CheckCircle, 30, "QS.Green").With(g => g.HorizontalAlignment = HorizontalAlignment.Center));
        badge.RenderTransformOrigin = new Point(0.5, 0.5);
        var pop = new ScaleTransform(0.3, 0.3);
        badge.RenderTransform = pop;
        var spring = new DoubleAnimation(0.3, 1, TimeSpan.FromSeconds(0.45))
        {
            BeginTime = TimeSpan.FromSeconds(0.15), EasingFunction = new BackEase { Amplitude = 0.6, EasingMode = EasingMode.EaseOut },
        };
        pop.BeginAnimation(ScaleTransform.ScaleXProperty, spring);
        pop.BeginAnimation(ScaleTransform.ScaleYProperty, spring);
        var tile = new Grid { Width = 88, Height = 88, HorizontalAlignment = HorizontalAlignment.Center };
        tile.Children.Add(new ProviderIconTile(p, 88));
        tile.Children.Add(badge);

        UIElement Tip(int number, string title, string detail, UIElement trailing) =>
            new Border
            {
                Padding = new Thickness(16, 12, 16, 12),
                Child = Bar(
                    Card(Text($"{number}", 12, FontWeights.Bold, "QS.Accent", align: TextAlignment.Center).With(t => t.VerticalAlignment = VerticalAlignment.Center),
                         radius: 12, back: "QS.AccentSoft", stroke: null).With(b => { b.Width = 24; b.Height = 24; }),
                    Stack(Text(title, 13, FontWeights.SemiBold), Text(detail, 11, brush: "QS.TextSecondary", wrap: true)).Margin(12, 0, 8, 0),
                    trailing),
            };
        UIElement Keycap(string label) =>
            Card(Text(label, 12, FontWeights.SemiBold, align: TextAlignment.Center).With(t => t.VerticalAlignment = VerticalAlignment.Center),
                 radius: 6, back: "QS.Hover").With(b => { b.MinWidth = 28; b.Height = 26; b.Padding = new Thickness(7, 0, 7, 0); b.Margin = new Thickness(4, 0, 0, 0); });

        var key = settings.Trigger.Key();
        var sample = Card(Row(new AIOrb { Width = 13, Height = 13 }, Text("Blur the email addresses", 13, brush: "QS.TextSecondary").Margin(7, 0, 0, 0)),
                          radius: 8, back: "QS.Hover").With(b => { b.Height = 28; b.Padding = new Thickness(10, 0, 10, 0); });
        ((StackPanel)sample.Child).VerticalAlignment = VerticalAlignment.Center;
        var tips = Card(Stack(
            Tip(1, "Take a screenshot", $"Tap {settings.Trigger.Short()}. Hold them to record instead.", Row(Keycap(key), Keycap(key))),
            Divider(52),
            Tip(2, "Describe an edit", "Type it under the preview and press Enter.", sample)), radius: 12);

        var body = Stack(
            tile,
            Text("You're all set", 28, FontWeights.SemiBold, align: TextAlignment.Center).Margin(0, 22, 0, 0),
            Text($"AI edits now run through {p.Name}, with your own account.", 16, brush: "QS.TextSecondary", wrap: true, align: TextAlignment.Center)
                .Margin(30, 4, 30, 0),
            tips.Margin(44, 30, 44, 0));
        body.VerticalAlignment = VerticalAlignment.Center;

        var footer = Bar(Text("Change this anytime in Settings → AI edits.", 13, brush: "QS.TextSecondary").With(t => t.VerticalAlignment = VerticalAlignment.Center),
                         null, Button("Done", onFinish, isDefault: true));
        var layout = PageLayout(footer, body);
        layout.Children.Insert(0, new Border { Child = Steps(model.Progress), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 18, 0, 0) }.Dock(Dock.Top));
        return layout;
    }
}
