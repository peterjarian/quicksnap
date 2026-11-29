namespace QuickSnap;

/// Whether the chosen AI CLI is usable, shown in Settings and used by the popup
/// to explain what's missing instead of failing on submit. UI thread only.
sealed class AIStatus
{
    public static readonly AIStatus Shared = new();

    public abstract record State
    {
        public sealed record Checking : State;
        /// Found the binary; `Version` is empty until a full check has run.
        public sealed record Ready(string Path, string Version) : State;
        public sealed record Missing : State;
        /// A custom path was set but nothing runnable is there.
        public sealed record BadPath(string Path) : State;
        /// The binary exists but `--version` failed.
        public sealed record Broken(string Message) : State;

        public bool IsBadPath => this is BadPath;
        public bool IsUsable => this is Ready;
    }

    public State Current { get; private set; } = new State.Checking();
    public event Action? Changed;

    private readonly Settings settings = Settings.Shared;
    private int generation;

    private AIStatus()
    {
        settings.ProviderChanged += () => App.OnUI(() => Refresh(full: true));
    }

    private void Set(State next)
    {
        if (next == Current) return;
        Current = next;
        Changed?.Invoke();
    }

    /// `full` also runs `--version` (Settings); otherwise only checks the binary exists (popup).
    public async void Refresh(bool full)
    {
        var gen = ++generation;
        var provider = settings.Provider;
        var pathOverride = settings.PathOverrideFor(provider);
        // Only show "checking" if it takes a moment, so quick checks don't flash.
        _ = ShowCheckingSoon(gen);

        State next;
        if (provider.AcpID is { } id)
        {
            next = await Task.Run<State>(() =>
            {
                try
                {
                    var agent = ACPRegistry.Lookup(id) ?? throw new InvalidOperationException();
                    var launch = ACPInstaller.Launch(agent);
                    return new State.Ready(launch.Executable, $"v{launch.Version ?? agent.Version}");
                }
                catch { return new State.Missing(); }
            });
        }
        else
        {
            try
            {
                var path = await Task.Run(() => AIEditor.ResolveBinary(provider, pathOverride));
                var known = !full && Current is State.Ready r && r.Path == path ? r.Version : "";
                next = new State.Ready(path, known);
                if (full)
                {
                    try { next = new State.Ready(path, await AIEditor.Version(path)); }
                    catch (Exception e) { next = new State.Broken(e.Message); }
                }
            }
            catch (AIError e) when (e.What == AIError.Kind.PathInvalid) { next = new State.BadPath(e.Path ?? ""); }
            catch { next = new State.Missing(); }
        }
        if (gen != generation) return;
        generation++; // cancels the pending "checking"
        Set(next);
    }

    private async Task ShowCheckingSoon(int gen)
    {
        await Task.Delay(400);
        if (gen == generation) Set(new State.Checking());
    }
}
