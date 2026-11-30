using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace QuickSnap;

/// What npx does on an agent's first start: it downloads the package into its own cache
/// (`<npm cache>\_npx\<hash>`) before the agent can answer. Copilot alone is over 200 MB, so
/// setup watches that folder fill up and shows real progress instead of a spinner.
sealed partial class NpxDownload
{
    public string Spec { get; }
    /// `<npm cache>\_npx\<hash>`: where npx installs `Spec`.
    public string Folder { get; }

    /// Whether the cache is QuickSnap's own, so nothing else installs there.
    public bool Owned { get; }

    public NpxDownload(string spec, string cache, bool owned)
    {
        Spec = spec;
        Owned = owned;
        // npx names the folder after the first 16 hex digits of the spec's SHA-512.
        var hash = Convert.ToHexStringLower(SHA512.HashData(Encoding.UTF8.GetBytes(spec)))[..16];
        Folder = Path.Combine(cache, "_npx", hash);
    }

    /// QuickSnap runs npx agents with a cache of its own (see `ACPInstaller.NpmCache`) unless the
    /// agent picks one itself.
    public static NpxDownload For(ACPAgent.Package package)
    {
        var theirs = (package.Env ?? []).Where(kv => kv.Key.Equals("npm_config_cache", StringComparison.OrdinalIgnoreCase))
            .Select(kv => kv.Value).FirstOrDefault(v => !string.IsNullOrEmpty(v));
        return theirs != null
            ? new NpxDownload(package.Name, Shell.Expand(theirs), owned: false)
            : new NpxDownload(package.Name, ACPInstaller.NpmCache, owned: true);
    }

    /// A spec with an exact version: once installed, npx starts it without downloading. Others
    /// (`@latest`, ranges) can download an update into the same folder at any start.
    public bool IsPinned => Split(Spec) is { } s && IsExact(s.Version);

    /// npx writes the folder's package.json last, once everything is in place.
    public bool IsComplete => File.Exists(Path.Combine(Folder, "package.json"));

    private bool IsLeftover => Directory.Exists(Path.Combine(Folder, "node_modules")) && !IsComplete;

    /// A download that was cut off (window closed, timed out) leaves node_modules without a
    /// package.json, and npx then fails on it every time instead of downloading again.
    /// Empties such a leftover so the next start begins fresh. Only in QuickSnap's own cache,
    /// where only QuickSnap's npx runs, and only while none of those is using this folder
    /// (`NpxActivity`, which also keeps new ones from starting until it's done).
    ///
    /// npm 11 also holds `concurrency.lock` there while it installs. A lock is only taken over
    /// once it's stale, or when this QuickSnap saw its own npx for the folder exit: an npx that
    /// outlived a QuickSnap crash keeps its install.
    public void RemoveLeftover()
    {
        if (!Owned) return;
        NpxActivity.WhileIdle(Folder, abandoned =>
        {
            try
            {
                if (!IsLeftover) return;
                var lockPath = Path.Combine(Folder, "concurrency.lock");
                if (Directory.Exists(lockPath))
                {
                    TimeSpan Age() => DateTime.UtcNow - Directory.GetLastWriteTimeUtc(lockPath);
                    // A live npm touches its lock every second. One QuickSnap saw exit leaves it
                    // untouched: give that a few seconds to show (npm rounds the time to seconds).
                    if (abandoned)
                    {
                        // Until it's been untouched long enough, or clearly is still being touched.
                        var deadline = DateTime.UtcNow + Untouched + TimeSpan.FromSeconds(1);
                        while (Age() < Untouched && DateTime.UtcNow < deadline)
                            Thread.Sleep(TimeSpan.FromMilliseconds(Math.Max(50, (Untouched - Age()).TotalMilliseconds + 50)));
                    }
                    if (Age() <= StaleLock && !(abandoned && Age() >= Untouched)) return;
                    Directory.Delete(lockPath, recursive: true);
                }
                // Like npm's mkdir: fails if someone else just took it.
                if (!CreateDirectoryW(lockPath, IntPtr.Zero)) return;
                try
                {
                    // Empties the folder and keeps it: npx installs into an empty folder like a new one.
                    var root = new DirectoryInfo(Folder);
                    foreach (var dir in root.EnumerateDirectories().Where(d => !d.Name.Equals("concurrency.lock", StringComparison.OrdinalIgnoreCase)))
                        dir.Delete(recursive: true);
                    foreach (var file in root.EnumerateFiles()) file.Delete();
                }
                finally { Directory.Delete(lockPath); }
            }
            catch { }
        });
    }

    /// npm treats its lock as stale after a minute without a touch; a little more to be safe.
    private static readonly TimeSpan StaleLock = TimeSpan.FromSeconds(90);
    /// Long enough without a touch to tell a lock nobody holds from one npm keeps touching.
    private static readonly TimeSpan Untouched = TimeSpan.FromSeconds(3.5);

    /// Unlike Directory.CreateDirectory, fails when the folder already exists.
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateDirectoryW(string path, IntPtr securityAttributes);


    /// Bytes downloaded so far (unpacked, as npx writes them).
    public long BytesOnDisk()
    {
        var modules = new DirectoryInfo(Path.Combine(Folder, "node_modules"));
        if (!modules.Exists) return 0;
        long total = 0;
        try
        {
            var options = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };
            var files = 0;
            foreach (var f in modules.EnumerateFiles("*", options))
            {
                // A listing reports a file's size as of when it was last closed, so a binary
                // still being written reads as 0 until it's done. Its open handle knows better.
                // A package usually has few files; past a few thousand the listing has to do.
                try { total += ++files <= 5000 ? OpenLength(f) : f.Length; } catch { }
            }
        }
        catch { }
        return total;
    }

    private static long OpenLength(FileInfo f)
    {
        try
        {
            using var handle = File.OpenHandle(f.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return RandomAccess.GetLength(handle);
        }
        catch { return f.Length; }
    }

    /// The package's unpacked size, plus the platform package it pulls in for this PC and its
    /// direct dependencies (at their latest version, close enough for a progress bar), from the
    /// npm registry. null when the registry can't be reached or doesn't say. Deeper dependencies
    /// aren't counted, so the setup screen stops showing a total once the download passes it.
    public async Task<long?> ExpectedBytes(CancellationToken cancel)
    {
        if (Split(Spec) is not { } spec || await Manifest(spec.Name, spec.Version, cancel) is not { } doc) return null;
        if (Size(doc) is not { } total) return null;
        var optional = doc["optionalDependencies"].Obj() ?? new JsonObject();
        var regular = (doc["dependencies"].Obj() ?? new JsonObject()).Where(kv => !optional.ContainsKey(kv.Key));
        var platform = optional
            .Select(kv => (Name: kv.Key, Version: kv.Value.Str()))
            .Where(d => d.Version is { } v && IsExact(v))
            .Select(async d => await Manifest(d.Name, d.Version!, cancel) is { } m && FitsThisPC(m) ? Size(m) ?? 0 : 0);
        var direct = regular
            .Select(kv => (Name: kv.Key, Version: kv.Value.Str() is { } v && IsExact(v) ? v : "latest"))
            .Select(async d => await Manifest(d.Name, d.Version, cancel) is { } m ? Size(m) ?? 0 : 0);
        total += (await Task.WhenAll(platform.Concat(direct))).Sum();
        return total > 0 ? total : null;
    }

    // Helpers

    /// "@scope/name@1.2.3" → ("@scope/name", "1.2.3"); no version means "latest".
    public static (string Name, string Version)? Split(string spec)
    {
        var at = spec.LastIndexOf('@');
        if (at <= 0) return spec.Length == 0 ? null : (spec, "latest");
        var (name, version) = (spec[..at], spec[(at + 1)..]);
        return name.Length == 0 || version.Length == 0 ? null : (name, version);
    }

    /// A full version (1.2.3, 1.2.3-beta.1+build), not a range like 1.2 or ^1.2.3.
    private static bool IsExact(string v) => FullVersion().IsMatch(v);

    [GeneratedRegex(@"^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$")]
    private static partial Regex FullVersion();

    private static long? Size(JsonObject doc) => doc["dist"].Obj()?["unpackedSize"].Num() is { } n ? (long)n : null;

    private static bool FitsThisPC(JsonObject doc)
    {
        var cpu = RuntimeInformation.OSArchitecture == Architecture.Arm64 ? "arm64" : "x64";
        bool Allows(string key, string value)
        {
            var list = doc[key].Arr()?.Select(n => n.Str()).OfType<string>().ToList();
            if (list is not { Count: > 0 }) return true;
            if (list.Contains("!" + value)) return false;
            return list.Contains(value) || list.All(s => s.StartsWith('!'));
        }
        return Allows("os", "win32") && Allows("cpu", cpu);
    }

    private static async Task<JsonObject?> Manifest(string name, string version, CancellationToken cancel)
    {
        try
        {
            var url = $"https://registry.npmjs.org/{name.Replace("/", "%2F")}/{Uri.EscapeDataString(version)}";
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancel);
            timeout.CancelAfter(TimeSpan.FromSeconds(15));
            return Json.ParseObject(await ACPRegistry.Http.GetStringAsync(url, timeout.Token));
        }
        catch { return null; }
    }
}

/// The npx agents QuickSnap is running right now, by install folder (setup, AI edits), and the
/// folders whose npx QuickSnap saw exit since it started.
static class NpxActivity
{
    private static readonly Lock Gate = new();
    private static readonly Dictionary<string, int> Running = new(StringComparer.OrdinalIgnoreCase);
    private static readonly HashSet<string> Exited = new(StringComparer.OrdinalIgnoreCase);

    /// Waits while setup clears the folder, so an npx never starts on a half-deleted one.
    public static void Begin(string folder)
    {
        lock (Gate)
        {
            Running[folder] = Running.GetValueOrDefault(folder) + 1;
            Exited.Remove(folder);
        }
    }

    public static void End(string folder)
    {
        lock (Gate)
        {
            if (Running.GetValueOrDefault(folder) > 1) { Running[folder]--; return; }
            Running.Remove(folder);
            Exited.Add(folder);
        }
    }

    /// Runs `body` if no QuickSnap npx uses `folder`, with new ones held off until it returns.
    /// `abandoned`: QuickSnap's last npx there has exited, so whatever lock it held is stale.
    public static void WhileIdle(string folder, Action<bool> body)
    {
        lock (Gate)
        {
            if (Running.ContainsKey(folder)) return;
            body(Exited.Contains(folder));
        }
    }
}
