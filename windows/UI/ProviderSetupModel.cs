using System.Net.Http;
using System.Net.Sockets;

namespace QuickSnap;

/// The one-time "who runs AI edits?" setup: pick the claude / codex CLI or any agent from
/// the ACP registry, then install it, connect, and sign in if needed. UI thread only.
sealed class ProviderSetupModel
{
    public enum Step { Choose, Connect, Done }

    public abstract record Phase
    {
        public sealed record Idle : Phase;
        public sealed record Installing(double? Fraction) : Phase;
        public sealed record Connecting : Phase;
        public sealed record NeedsAuth(IReadOnlyList<ACPSession.AuthMethod> Methods) : Phase;
        /// A sign-in is running (browser flow), or was handed to a terminal (`Terminal == true`).
        public sealed record SigningIn(string Method, bool Terminal) : Phase;
        public sealed record Ready(string Detail) : Phase;
        /// The built-in CLI isn't installed.
        public sealed record MissingCLI : Phase;
        /// npx / uvx isn't on PATH.
        public sealed record MissingRunner(string Runner) : Phase;
        public sealed record Failed(string Message) : Phase;
        /// The download itself failed (offline, server error, bad checksum).
        public sealed record InstallFailed(string Message) : Phase;
        /// A custom path for the built-in CLI (from Settings) points at nothing runnable.
        public sealed record BadPath(string Path) : Phase;
    }

    /// Plain words for the errors people actually hit while downloading.
    public static string Friendly(Exception error) =>
        error is HttpRequestException or SocketException or TimeoutException or TaskCanceledException
            ? "Your PC seems to be offline. Check your internet connection, then try again."
            : error.Message;

    public event Action? Changed;

    public Step CurrentStep { get; private set; } = Step.Choose;
    public Phase CurrentPhase { get; private set; } = new Phase.Idle();
    public IReadOnlyList<ACPSession.ModelOption> Models { get; private set; } = [];
    /// Providers ready without any setup (installed CLIs, downloaded agents).
    public HashSet<AIProvider> Installed { get; private set; } = [];
    /// What setup actually connected: the selection, or for Claude Code / Codex without their
    /// CLI, the official ACP version QuickSnap installs instead (same account).
    public AIProvider? Effective { get; private set; }
    /// npx downloading the agent on its first start: bytes so far, and the total when the
    /// registry says. null when nothing is being downloaded.
    public FetchProgress? Fetch { get; private set; }
    public sealed record FetchProgress(long Done, long? Total)
    {
        /// The registry's total, while it still holds: it leaves out deeper dependencies, so
        /// past it only the amount so far is shown.
        public long? KnownTotal => Total is { } t && Done <= t ? t : null;
    }

    private string query = "";
    public string Query
    {
        get => query;
        set { if (query != value) { query = value; Changed?.Invoke(); } }
    }

    private AIProvider? selection;
    public AIProvider? Selection
    {
        get => selection;
        set { if (selection != value) { selection = value; Changed?.Invoke(); } }
    }

    private string model = "";
    public string Model
    {
        get => model;
        set { if (model != value) { model = value; Changed?.Invoke(); } }
    }

    private CancellationTokenSource? work;
    /// Each install / connect / sign-in run gets a number; results from an older run
    /// (after Back, Try Again or Cancel) are ignored.
    private int attempt;

    public ProviderSetupModel(AIProvider? selection = null)
    {
        this.selection = selection;
    }

    private void Set(Phase phase)
    {
        CurrentPhase = phase;
        Changed?.Invoke();
    }

    /// Hand-ranked by how widely used each agent is; the registry itself has no popularity data.
    /// Anything not listed follows alphabetically.
    private static readonly string[] Popularity =
    [
        "claude", "codex", "gemini", "github-copilot-cli", "cursor", "opencode", "cline", "amp-acp",
        "goose", "kilo", "qwen-code", "junie", "kiro", "auggie", "factory-droid", "mistral-vibe",
        "devin", "grok-build", "antigravity-acp", "kimi-code", "qoder", "codebuddy-code", "poolside",
    ];

    /// Registry entries that are the same product as a built-in CLI (same account, same agent).
    private static readonly HashSet<string> Twins = ["claude-acp", "codex-acp"];

    /// Every provider in one list: by popularity, or by match quality then popularity while searching.
    public List<AIProvider> Options(IReadOnlyList<ACPAgent> agents)
    {
        var q = Query.Trim().ToLowerInvariant();
        // Lower is better; null = no match. Names beat ids beat descriptions, which only count from 3 letters.
        int? Score(string name, string id, IEnumerable<string> other)
        {
            if (q.Length == 0) return 0;
            var n = name.ToLowerInvariant();
            if (n.StartsWith(q, StringComparison.Ordinal)) return 0;
            if (SplitWords(n).Any(w => w.StartsWith(q, StringComparison.Ordinal))) return 1;
            if (n.Contains(q) || id.ToLowerInvariant().Contains(q)) return 2;
            if (q.Length >= 3 && other.Any(o => o.ToLowerInvariant().Contains(q))) return 3;
            return null;
        }
        static int Rank(AIProvider p)
        {
            var i = Array.IndexOf(Popularity, p.IsACP ? p.IconID : p.RawValue);
            return i < 0 ? Popularity.Length : i;
        }
        var all = new List<(AIProvider Provider, int? Score)>();
        foreach (var p in AIProvider.BuiltIn)
            all.Add((p, Score(p.Name, p.BinaryName, [BuiltInDescription(p), p == AIProvider.Claude ? "anthropic" : "openai"])));
        foreach (var a in agents.Where(a => !Twins.Contains(a.Id)))
            all.Add((AIProvider.Acp(a.Id), Score(a.Name, a.Id, [a.Description, .. a.Authors ?? []])));
        return [.. all.Where(x => x.Score != null)
            .OrderBy(x => x.Score).ThenBy(x => Rank(x.Provider)).ThenBy(x => x.Provider.Name.ToLowerInvariant(), StringComparer.Ordinal)
            .Select(x => x.Provider)];
    }

    private static IEnumerable<string> SplitWords(string s)
    {
        var start = -1;
        for (var i = 0; i <= s.Length; i++)
        {
            var inWord = i < s.Length && char.IsLetterOrDigit(s[i]);
            if (inWord && start < 0) start = i;
            if (!inWord && start >= 0) { yield return s[start..i]; start = -1; }
        }
    }

    public static string BuiltInDescription(AIProvider p) =>
        p == AIProvider.Claude ? "Anthropic's coding agent. Uses the claude CLI you're signed into."
        : p == AIProvider.Codex ? "OpenAI's coding agent. Uses the codex CLI you're signed into."
        : p.AcpAgent?.Description ?? "";

    public async void RefreshInstalled(IReadOnlyList<ACPAgent> agents)
    {
        var found = await Task.Run(() =>
        {
            var set = new HashSet<AIProvider>();
            foreach (var p in AIProvider.BuiltIn)
            {
                try { AIEditor.ResolveBinary(p, Settings.Shared.PathOverrideFor(p)); set.Add(p); } catch { }
            }
            foreach (var a in agents)
                if (a.RunMethod is ACPAgent.Method.Binary && ACPInstaller.IsInstalled(a)) set.Add(AIProvider.Acp(a.Id));
            return set;
        });
        Installed = found;
        Changed?.Invoke();
    }

    // MARK: Connecting

    private async void Start(Func<int, CancellationToken, Task> body)
    {
        work?.Cancel();
        var source = work = new CancellationTokenSource();
        var a = ++attempt;
        try { await body(a, source.Token); }
        catch (OperationCanceledException) { }
        catch (Exception e)
        {
            if (IsCurrent(a)) Set(new Phase.Failed(e.Message));
        }
    }

    private bool IsCurrent(int a) => attempt == a;

    public void Connect()
    {
        if (Selection is not { } p) return;
        Effective = null;
        CurrentStep = Step.Connect;
        Models = [];
        model = Settings.Shared.ModelFor(p);
        Changed?.Invoke();
        Start((a, cancel) => Run(p, a, cancel));
    }

    /// Stops whatever is running (download, connection, sign-in).
    public void Cancel()
    {
        work?.Cancel();
        work = null;
        attempt++;
        Fetch = null;
    }

    public void Back()
    {
        Cancel();
        CurrentStep = Step.Choose;
        Effective = null;
        Set(new Phase.Idle());
    }

    public void Retry()
    {
        if (Selection is { } p) Start((a, cancel) => Run(p, a, cancel));
    }

    private async Task Run(AIProvider p, int a, CancellationToken cancel)
    {
        Set(new Phase.Connecting());
        if (p.AcpID is { } id)
        {
            Effective = p;
            await RunACP(id, a, cancel);
            return;
        }
        var pathOverride = Settings.Shared.PathOverrideFor(p);
        try
        {
            var detail = await Task.Run(async () =>
            {
                var path = AIEditor.ResolveBinary(p, pathOverride);
                var version = await AIEditor.Version(path);
                return string.Join(" · ", new[] { version, Shell.Tilde(path) }.Where(s => s.Length > 0));
            }, cancel);
            if (!IsCurrent(a)) return;
            Effective = p;
            Set(new Phase.Ready(detail));
        }
        catch (AIError e) when (e.What == AIError.Kind.CliNotFound)
        {
            if (!IsCurrent(a)) return;
            // No CLI: install the official ACP version instead, when it can run here.
            if (p.AcpTwin is { } twin && ACPRegistry.Lookup(twin) is { } agent
                && (ACPInstaller.Runner(agent) is not { } runner || Shell.Which(runner) != null))
            {
                Effective = AIProvider.Acp(twin);
                // Start from the model saved for that version, if one was ever saved
                // ("" is a real choice there: the agent's default).
                if (Settings.Shared.SavedACPModel(twin) is { } saved) model = saved;
                await RunACP(twin, a, cancel);
            }
            else
            {
                Set(new Phase.MissingCLI());
            }
        }
        catch (AIError e) when (e.What == AIError.Kind.PathInvalid)
        {
            if (IsCurrent(a)) Set(new Phase.BadPath(e.Path ?? ""));
        }
    }

    private async Task RunACP(string id, int a, CancellationToken cancel)
    {
        if (ACPRegistry.Lookup(id) is not { } agent)
        {
            Set(new Phase.Failed("This agent isn't in the registry anymore."));
            return;
        }
        if (!await Task.Run(() => ACPInstaller.IsInstalled(agent), cancel))
        {
            if (!IsCurrent(a)) return;
            if (ACPInstaller.Runner(agent) is { } runner) { Set(new Phase.MissingRunner(runner)); return; }
            Set(new Phase.Installing(null));
            try
            {
                var last = 0.0;
                await Task.Run(() => ACPInstaller.Install(agent, f =>
                {
                    if (f - last < 0.01 && f < 1) return; // a hundred updates are plenty
                    last = f;
                    App.OnUI(() => { if (IsCurrent(a) && CurrentPhase is Phase.Installing) Set(new Phase.Installing(f)); });
                }, cancel), cancel);
            }
            catch (OperationCanceledException) when (cancel.IsCancellationRequested) { throw; }
            catch (Exception e)
            {
                if (IsCurrent(a)) Set(new Phase.InstallFailed(Friendly(e)));
                return;
            }
            Installed.Add(AIProvider.Acp(id));
        }
        if (!IsCurrent(a)) return;
        Set(new Phase.Connecting());
        CancellationTokenSource? watching = null;
        NpxDownload? downloading = null;
        double startTimeout = 240;
        if (agent.RunMethod is ACPAgent.Method.Npx npx)
        {
            var download = NpxDownload.For(npx.Package);
            if (!await Task.Run(() => download.IsComplete, cancel))
            {
                downloading = download;
                await Task.Run(download.RemoveLeftover, cancel);
                if (!IsCurrent(a)) return;
                // On a slow connection the download alone can take many minutes. The bar shows
                // it's moving, and Back stops it.
                startTimeout = 1800;
                Fetch = new FetchProgress(0, null);
                watching = CancellationTokenSource.CreateLinkedTokenSource(cancel);
                Watch(download, a, watching.Token);
                Changed?.Invoke();
            }
        }
        ACPSession.ProbeResult probe;
        try { probe = await Task.Run(() => ACPSession.Probe(agent, cancel, startTimeout), cancel); }
        finally
        {
            watching?.Cancel();
            watching?.Dispose();
            if (IsCurrent(a)) Fetch = null;
            // The probe has killed npx and its process tree by now.
            downloading?.ReleaseLock();
        }
        if (!IsCurrent(a)) return;
        switch (probe)
        {
            case ACPSession.ProbeResult.Ready ready:
                Models = ready.Models;
                Settings.Shared.SetACPModelOptions(ready.Models, id);
                if (model.Length > 0 && !ready.Models.Any(m => m.Id == model)) model = "";
                var how = agent.RunMethod switch
                {
                    ACPAgent.Method.Binary => "installed by QuickSnap",
                    ACPAgent.Method.Npx => "runs with npx",
                    ACPAgent.Method.Uvx => "runs with uvx",
                    _ => null,
                };
                var current = ready.Models.FirstOrDefault(m => m.Id == ready.Current)?.Name;
                var named = current == null || current.StartsWith("default", StringComparison.OrdinalIgnoreCase) ? null : $"default model {current}";
                Set(new Phase.Ready(string.Join(" · ", new[] { $"v{ready.Version ?? agent.Version}", how, named }.OfType<string>())));
                break;
            case ACPSession.ProbeResult.NeedsAuth auth:
                Set(new Phase.NeedsAuth(auth.Methods));
                break;
            case ACPSession.ProbeResult.Failed failed:
                Set(new Phase.Failed(failed.Message));
                break;
        }
    }

    /// Follows npx filling its cache folder until the download is complete.
    private async void Watch(NpxDownload download, int a, CancellationToken cancel)
    {
        _ = Task.Run(async () =>
        {
            if (await download.ExpectedBytes(cancel) is not { } total) return;
            App.OnUI(() =>
            {
                if (cancel.IsCancellationRequested || !IsCurrent(a) || Fetch == null) return;
                Fetch = Fetch with { Total = total };
                Changed?.Invoke();
            });
        }, cancel);
        try
        {
            while (!cancel.IsCancellationRequested)
            {
                var (done, complete) = await Task.Run(() => (download.BytesOnDisk(), download.IsComplete), cancel);
                if (cancel.IsCancellationRequested || !IsCurrent(a) || Fetch == null) return;
                Fetch = complete ? null : Fetch with { Done = done };
                Changed?.Invoke();
                if (complete) return;
                await Task.Delay(500, cancel);
            }
        }
        catch (OperationCanceledException) { }
    }

    public void SignIn(ACPSession.AuthMethod method)
    {
        if ((Effective ?? Selection)?.AcpID is not { } id || ACPRegistry.Lookup(id) is not { } agent) return;
        Set(new Phase.SigningIn(method.Name, method.Type == "terminal"));
        Start(async (a, cancel) =>
        {
            await Task.Run(() => ACPSession.Authenticate(agent, method, cancel), cancel);
            if (method.Type == "terminal") return; // the user comes back and presses Check Again
            if (IsCurrent(a)) await RunACP(id, a, cancel);
        });
    }

    /// Saves the choice.
    public void Finish()
    {
        if ((Effective ?? Selection) is not { } p) return;
        var s = Settings.Shared;
        s.Provider = p;
        if (p.IsACP) s.SetModel(Model, p);
        s.ProviderSetupDone = true;
        AIStatus.Shared.Refresh(full: true);
    }

    /// "Use …": save the choice and show the finished screen.
    public void Complete()
    {
        Finish();
        CurrentStep = Step.Done;
        Changed?.Invoke();
    }

    /// Where the step indicator is: 0 choose, 1 install, 2 connect, 3 done.
    public (int Current, int Completed) Progress => CurrentStep switch
    {
        Step.Choose => (0, 0),
        Step.Done => (3, 4),
        _ => CurrentPhase switch
        {
            Phase.Installing or Phase.InstallFailed or Phase.MissingCLI or Phase.MissingRunner or Phase.BadPath => (1, 1),
            Phase.Ready => (3, 3),
            Phase.Connecting when Fetch != null => (1, 1),
            _ => (2, 2),
        },
    };

    public bool IsReady => CurrentPhase is Phase.Ready;
}
