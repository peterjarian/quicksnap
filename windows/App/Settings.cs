using System.IO;
using System.Text.Json;

namespace QuickSnap;

enum TriggerMode { BothControl, BothShift, Either }

static class TriggerModes
{
    public static readonly TriggerMode[] All = [TriggerMode.BothControl, TriggerMode.BothShift, TriggerMode.Either];

    public static string Title(this TriggerMode m) => m switch
    {
        TriggerMode.BothControl => "Both Ctrl keys",
        TriggerMode.BothShift => "Both Shift keys",
        _ => "Both Ctrl or both Shift",
    };

    public static string Chord(this TriggerMode m) => m == TriggerMode.BothShift ? "Shift+Shift" : "Ctrl+Ctrl";

    /// The key name on one keycap.
    public static string Key(this TriggerMode m) => m == TriggerMode.BothShift ? "Shift" : "Ctrl";

    public static string Short(this TriggerMode m) => m switch
    {
        TriggerMode.BothControl => "both Ctrl keys",
        TriggerMode.BothShift => "both Shift keys",
        _ => "both Ctrl or both Shift keys",
    };

    public static string Raw(this TriggerMode m) => m switch
    {
        TriggerMode.BothControl => "bothControl",
        TriggerMode.BothShift => "bothShift",
        _ => "either",
    };

    public static TriggerMode Parse(string? raw) => raw switch
    {
        "bothControl" => TriggerMode.BothControl,
        "bothShift" => TriggerMode.BothShift,
        _ => TriggerMode.Either,
    };
}

/// Who runs AI edits: the user's own `claude` / `codex` CLI, or any agent from the
/// ACP registry (spoken to over the Agent Client Protocol).
sealed record AIProvider
{
    private readonly string kind;
    /// The registry id, for ACP agents.
    public string? AcpID { get; }

    private AIProvider(string kind, string? acpID) { this.kind = kind; AcpID = acpID; }

    public static readonly AIProvider Claude = new("claude", null);
    public static readonly AIProvider Codex = new("codex", null);
    public static AIProvider Acp(string id) => new("acp", id);
    public static readonly AIProvider[] BuiltIn = [Claude, Codex];

    public static AIProvider? Parse(string? raw) => raw switch
    {
        "claude" => Claude,
        "codex" => Codex,
        { Length: > 4 } s when s.StartsWith("acp:", StringComparison.Ordinal) => Acp(s[4..]),
        _ => null,
    };

    public string RawValue => IsACP ? $"acp:{AcpID}" : kind;

    /// The ID. The generated record ToString would print every property, and `Listed` returns
    /// the provider itself, so it recursed until the stack ran out (setup hung on "Connecting…").
    public override string ToString() => RawValue;
    public string ID => RawValue;
    public bool IsACP => kind == "acp";

    /// The registry's ACP version of a built-in CLI, installed when the CLI itself is missing.
    public string? AcpTwin => kind switch { "claude" => "claude-acp", "codex" => "codex-acp", _ => null };

    /// How this provider appears in the setup list: the ACP versions of Claude Code and
    /// Codex are shown as those two.
    public AIProvider Listed => AcpID == Claude.AcpTwin ? Claude : AcpID == Codex.AcpTwin ? Codex : this;

    public ACPAgent? AcpAgent => AcpID is { } id ? ACPRegistry.Lookup(id) : null;

    public string Name => kind switch
    {
        "claude" => "Claude Code",
        "codex" => "Codex",
        _ => AcpAgent?.Name ?? AcpID!,
    };

    /// Registry icon to show for this provider (the built-in CLIs borrow their ACP twins').
    public string IconID => AcpTwin ?? AcpID!;

    public string BinaryName => IsACP ? AcpID! : kind;

    /// Empty for ACP agents: they use their own default unless the user picks a model.
    public string DefaultModel => kind switch { "claude" => "haiku", "codex" => "gpt-6-luna", _ => "" };

    /// Small, fast models worth offering; the user can still type any other.
    public IReadOnlyList<(string ID, string Label)> SuggestedModels => kind switch
    {
        "claude" => [("haiku", "Haiku · fastest"), ("sonnet", "Sonnet"), ("opus", "Opus · slowest")],
        "codex" => [("gpt-6-luna", "gpt-6-luna · fastest")],
        _ => [("", "Agent default"), .. Settings.Shared.ACPModelOptions(AcpID!).Select(m => (m.Id, m.Name))],
    };

    /// A PowerShell command.
    public string InstallCommand => kind switch
    {
        "claude" => "irm https://claude.ai/install.ps1 | iex",
        "codex" => "npm install -g @openai/codex",
        _ => "",
    };

    public string InstallURL => kind switch
    {
        "claude" => "https://docs.claude.com/en/docs/claude-code/setup",
        "codex" => "https://github.com/openai/codex",
        _ => AcpAgent?.Homepage ?? "https://agentclientprotocol.com/get-started/registry",
    };
}

/// Fixed interaction timings (chosen to feel natural, deliberately not user settings). In seconds.
static class Timing
{
    /// The hold ring appears after this, so quick taps never flash any UI.
    public const double HoldRingDelay = 0.3;
    /// Hold the shortcut this long and the screenshot turns into a recording
    /// (the ring then has a full second to read and fill).
    public const double HoldToRecord = 1.3;
    /// Untouched popup lifetime.
    public const double ScreenshotVisible = 4.0;
    public const double RecordingVisible = 6.0;
    /// After the pointer leaves the popup.
    public const double LeaveGrace = 1.5;
    /// After the user engaged (focused the AI field, got an edit result).
    public const double AfterEngaged = 8.0;
    public const double FadeIn = 0.18;
    public const double FadeOutTimed = 0.35;
    public const double FadeOutDismiss = 0.15;
}

/// App settings, persisted in %APPDATA%\QuickSnap\settings.json. Safe to read from any thread.
sealed class Settings
{
    // Declared before `Shared`: static fields are set up in order, and the constructor reads the file with these.
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
    };

    public static readonly Settings Shared = new();

    private sealed class Data
    {
        public string Trigger { get; set; } = "either";
        public string Provider { get; set; } = "claude";
        public string ClaudeModel { get; set; } = AIProvider.Claude.DefaultModel;
        public string CodexModel { get; set; } = AIProvider.Codex.DefaultModel;
        /// Chosen model per ACP agent id ("" = the agent's default).
        public Dictionary<string, string> AcpModels { get; set; } = [];
        public string ClaudePath { get; set; } = "";
        public string CodexPath { get; set; } = "";
        /// Where captures are saved; null = Pictures\QuickSnap.
        public string? CapturesPath { get; set; }
        /// The welcome page of the first-run onboarding was seen.
        public bool WelcomeSeen { get; set; }
        /// The one-time AI provider setup has been completed (or skipped).
        public bool ProviderSetupDone { get; set; }
        /// Models each ACP agent reported during setup, so Settings can offer them.
        public Dictionary<string, List<ACPSession.ModelOption>> AcpModelCatalog { get; set; } = [];
    }

    private static string FilePath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "QuickSnap", "settings.json");

    private readonly Lock gate = new();
    private readonly Data d;

    /// Raised after any setting changes, on the thread that changed it.
    public event Action? Changed;
    public event Action? ProviderChanged;
    public event Action? TriggerChanged;

    private Settings()
    {
        Data? loaded = null;
        try { loaded = JsonSerializer.Deserialize<Data>(File.ReadAllText(FilePath), JsonOptions); } catch { }
        d = loaded ?? new Data();
        d.AcpModels ??= [];
        d.AcpModelCatalog ??= [];
    }

    private T Read<T>(Func<Data, T> get) { lock (gate) return get(d); }

    private void Write(Action<Data> set, Action? also = null)
    {
        lock (gate)
        {
            set(d);
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
                var temp = FilePath + ".tmp";
                File.WriteAllText(temp, JsonSerializer.Serialize(d, JsonOptions));
                File.Move(temp, FilePath, overwrite: true);
            }
            catch { }
        }
        also?.Invoke();
        Changed?.Invoke();
    }

    public TriggerMode Trigger
    {
        get => Read(d => TriggerModes.Parse(d.Trigger));
        set { if (value != Trigger) Write(d => d.Trigger = value.Raw(), () => TriggerChanged?.Invoke()); }
    }

    public AIProvider Provider
    {
        get => Read(d => AIProvider.Parse(d.Provider) ?? AIProvider.Claude);
        set { if (value != Provider) Write(d => d.Provider = value.RawValue, () => ProviderChanged?.Invoke()); }
    }

    public string? CapturesPath
    {
        get => Read(d => d.CapturesPath);
        set => Write(d => d.CapturesPath = value);
    }

    public bool WelcomeSeen
    {
        get => Read(d => d.WelcomeSeen);
        set => Write(d => d.WelcomeSeen = value);
    }

    public bool ProviderSetupDone
    {
        get => Read(d => d.ProviderSetupDone);
        set => Write(d => d.ProviderSetupDone = value);
    }

    /// The current provider's model.
    public string Model
    {
        get => ModelFor(Provider);
        set => SetModel(value, Provider);
    }

    public string ModelFor(AIProvider p) => Read(d =>
        p == AIProvider.Claude ? d.ClaudeModel
        : p == AIProvider.Codex ? d.CodexModel
        : d.AcpModels.GetValueOrDefault(p.AcpID!, ""));

    public void SetModel(string model, AIProvider p) => Write(d =>
    {
        if (p == AIProvider.Claude) d.ClaudeModel = model;
        else if (p == AIProvider.Codex) d.CodexModel = model;
        else d.AcpModels[p.AcpID!] = model;
    });

    /// The model saved for an ACP agent, or null if none was ever saved ("" is a real choice: the agent's default).
    public string? SavedACPModel(string id) => Read(d => d.AcpModels.TryGetValue(id, out var m) ? m : null);

    /// Custom binary path; only the built-in CLIs have one (ACP agents are managed by QuickSnap).
    public string PathOverride
    {
        get => PathOverrideFor(Provider);
        set => SetPathOverride(value, Provider);
    }

    public string PathOverrideFor(AIProvider p) => Read(d =>
        p == AIProvider.Claude ? d.ClaudePath : p == AIProvider.Codex ? d.CodexPath : "");

    public void SetPathOverride(string path, AIProvider p)
    {
        if (p.IsACP) return;
        Write(d => { if (p == AIProvider.Claude) d.ClaudePath = path; else d.CodexPath = path; });
    }

    public IReadOnlyList<ACPSession.ModelOption> ACPModelOptions(string id) =>
        Read(d => d.AcpModelCatalog.TryGetValue(id, out var list) ? list.ToArray() : []);

    public void SetACPModelOptions(IEnumerable<ACPSession.ModelOption> options, string id) =>
        Write(d => d.AcpModelCatalog[id] = [.. options]);

    public string CapturesFolder
    {
        get
        {
            var path = CapturesPath
                ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "QuickSnap");
            try { Directory.CreateDirectory(path); } catch { }
            return path;
        }
    }

    public bool UsesDefaultCapturesFolder => CapturesPath == null;
}
