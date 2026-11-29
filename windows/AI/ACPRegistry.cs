using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace QuickSnap;

/// One agent from the ACP registry (https://agentclientprotocol.com/get-started/registry).
sealed record ACPAgent
{
    public string Id { get; init; } = "";
    public string Name { get; init; } = "";
    public string Version { get; init; } = "";
    public string Description { get; init; } = "";
    public string? Repository { get; init; }
    public string? Website { get; init; }
    public List<string>? Authors { get; init; }
    public string? License { get; init; }
    public string? Icon { get; init; }
    public DistributionInfo? Distribution { get; init; }

    public sealed record DistributionInfo
    {
        public Dictionary<string, BinaryTarget>? Binary { get; init; }
        public Package? Npx { get; init; }
        public Package? Uvx { get; init; }
    }

    public sealed record BinaryTarget
    {
        public string Archive { get; init; } = "";
        public string Cmd { get; init; } = "";
        public List<string>? Args { get; init; }
        public Dictionary<string, string>? Env { get; init; }
        public string? Sha256 { get; init; }
    }

    public sealed record Package
    {
        /// The registry calls this field "package".
        [JsonPropertyName("package")]
        public string Name { get; init; } = "";
        public List<string>? Args { get; init; }
        public Dictionary<string, string>? Env { get; init; }
    }

    /// How QuickSnap runs this agent on this PC, best option first.
    public abstract record Method
    {
        public sealed record Binary(BinaryTarget Target) : Method;
        public sealed record Npx(Package Package) : Method;
        public sealed record Uvx(Package Package) : Method;

        public string Label => this switch { Binary => "Download", Npx => "npx", _ => "uvx" };
    }

    /// Windows 11 on ARM also runs x64 programs, so those are the second choice there. (Windows 10 on ARM doesn't.)
    public static readonly string[] PlatformKeys = RuntimeInformation.OSArchitecture != Architecture.Arm64 ? ["windows-x86_64"]
        : Environment.OSVersion.Version.Build >= 22000 ? ["windows-aarch64", "windows-x86_64"]
        : ["windows-aarch64"];

    public Method? RunMethod
    {
        get
        {
            foreach (var key in PlatformKeys)
                if (Distribution?.Binary?.GetValueOrDefault(key) is { } b) return new Method.Binary(b);
            if (Distribution?.Npx is { } n) return new Method.Npx(n);
            if (Distribution?.Uvx is { } u) return new Method.Uvx(u);
            return null;
        }
    }

    public string? Homepage => Website ?? Repository;
}

/// The ACP registry: a bundled snapshot (acp-registry.json next to the program) for offline use,
/// replaced by a cached copy of the live registry once one has been fetched. Safe from any thread.
static class ACPRegistry
{
    public const string URL = "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json";

    public static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(30) };

    private static readonly Lock Gate = new();
    private static IReadOnlyList<ACPAgent>? snapshot;
    private static bool refreshing;

    /// Raised (on any thread) when the agent list or the refreshing state changes.
    public static event Action? Changed;

    /// Agents runnable on this PC, sorted by name.
    public static IReadOnlyList<ACPAgent> Agents
    {
        get { lock (Gate) return snapshot ??= LoadLocal(); }
    }

    public static bool Refreshing { get { lock (Gate) return refreshing; } }

    public static ACPAgent? Lookup(string id) => Agents.FirstOrDefault(a => a.Id == id);

    public static async void Refresh()
    {
        lock (Gate)
        {
            if (refreshing) return;
            refreshing = true;
        }
        Changed?.Invoke();
        try
        {
            var data = await Http.GetByteArrayAsync(URL).ConfigureAwait(false);
            var fresh = Decode(data);
            try
            {
                Directory.CreateDirectory(SupportDir);
                File.WriteAllBytes(CachePath, data);
            }
            catch { }
            lock (Gate) snapshot = fresh;
        }
        catch { } // offline: keep what we have
        finally
        {
            lock (Gate) refreshing = false;
            Changed?.Invoke();
        }
    }

    // MARK: Loading

    /// %LOCALAPPDATA%\QuickSnap: installed agents, the registry cache and downloaded icons.
    public static string SupportDir => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "QuickSnap");

    public static string CachePath => Path.Combine(SupportDir, "acp-registry.json");

    private static IReadOnlyList<ACPAgent> LoadLocal()
    {
        foreach (var path in new[] { CachePath, Path.Combine(AppContext.BaseDirectory, "acp-registry.json") })
        {
            try
            {
                var agents = Decode(File.ReadAllBytes(path));
                if (agents.Count > 0) return agents;
            }
            catch { }
        }
        return [];
    }

    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true };

    public static IReadOnlyList<ACPAgent> Decode(byte[] data)
    {
        using var doc = JsonDocument.Parse(data);
        var agents = new List<ACPAgent>();
        foreach (var entry in doc.RootElement.GetProperty("agents").EnumerateArray())
        {
            // Skips entries this version can't read instead of failing the whole registry.
            ACPAgent? a;
            try { a = entry.Deserialize<ACPAgent>(JsonOptions); } catch { continue; }
            if (a == null || !entry.TryGetProperty("id", out _) || !entry.TryGetProperty("name", out _)
                || !entry.TryGetProperty("version", out _) || !entry.TryGetProperty("description", out _)) continue;
            if (!ACPInstaller.IsSafeComponent(a.Id)) continue;
            var usable = a.RunMethod switch
            {
                ACPAgent.Method.Binary b => b.Target.Archive.Length > 0 && b.Target.Cmd.Length > 0,
                ACPAgent.Method.Npx n => n.Package.Name.Length > 0,
                ACPAgent.Method.Uvx u => u.Package.Name.Length > 0,
                _ => false,
            };
            if (!usable) continue;
            agents.Add(a);
        }
        agents.Sort((x, y) => string.Compare(x.Name, y.Name, StringComparison.CurrentCultureIgnoreCase));
        return agents;
    }
}
