using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace QuickSnap;

/// What npx does on an agent's first start: it downloads the package into its own cache
/// (`<npm cache>\_npx\<hash>`) before the agent can answer. Copilot alone is over 200 MB, so
/// setup watches that folder fill up and shows real progress instead of a spinner.
sealed class NpxDownload
{
    public string Spec { get; }
    /// `<npm cache>\_npx\<hash>`: where npx installs `Spec`.
    public string Folder { get; }

    public NpxDownload(string spec)
    {
        Spec = spec;
        // npx names the folder after the first 16 hex digits of the spec's SHA-512.
        var hash = Convert.ToHexStringLower(SHA512.HashData(Encoding.UTF8.GetBytes(spec)))[..16];
        Folder = Path.Combine(CacheDir(), "_npx", hash);
    }

    /// npx writes the folder's package.json last, once everything is in place.
    public bool IsComplete => File.Exists(Path.Combine(Folder, "package.json"));

    /// A download that was cut off (window closed, timed out) leaves node_modules without a
    /// package.json, and npx then fails on it every time instead of downloading again.
    /// Removes such a leftover so the next start begins fresh.
    public void RemoveLeftover()
    {
        try { if (Directory.Exists(Folder) && !IsComplete) Directory.Delete(Folder, recursive: true); } catch { }
    }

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

    /// The package's unpacked size plus the platform package it pulls in for this PC, from the
    /// npm registry. null when the registry can't be reached or doesn't say.
    public async Task<long?> ExpectedBytes(CancellationToken cancel)
    {
        if (Split(Spec) is not { } spec || await Manifest(spec.Name, spec.Version, cancel) is not { } doc) return null;
        if (Size(doc) is not { } total) return null;
        var optional = doc["optionalDependencies"].Obj() ?? new JsonObject();
        var extras = await Task.WhenAll(optional
            .Select(kv => (Name: kv.Key, Version: kv.Value.Str()))
            .Where(d => d.Version is { } v && IsExact(v))
            .Select(async d => await Manifest(d.Name, d.Version!, cancel) is { } m && FitsThisPC(m) ? Size(m) ?? 0 : 0));
        total += extras.Sum();
        return total > 0 ? total : null;
    }

    // Helpers

    /// `npm_config_cache`, else `cache=` in ~\.npmrc, else npm's default %LocalAppData%\npm-cache.
    private static string CacheDir()
    {
        if (Environment.GetEnvironmentVariable("npm_config_cache") is { Length: > 0 } c) return Shell.Expand(c);
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        try
        {
            foreach (var line in File.ReadLines(Path.Combine(home, ".npmrc")))
            {
                var parts = line.Split('=', 2, StringSplitOptions.TrimEntries);
                if (parts.Length == 2 && parts[0] == "cache" && parts[1].Length > 0) return Shell.Expand(parts[1]);
            }
        }
        catch { }
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "npm-cache");
    }

    /// "@scope/name@1.2.3" → ("@scope/name", "1.2.3"); no version means "latest".
    public static (string Name, string Version)? Split(string spec)
    {
        var at = spec.LastIndexOf('@');
        if (at <= 0) return spec.Length == 0 ? null : (spec, "latest");
        var (name, version) = (spec[..at], spec[(at + 1)..]);
        return name.Length == 0 || version.Length == 0 ? null : (name, version);
    }

    private static bool IsExact(string v) => v.Length > 0 && char.IsDigit(v[0]) && !v.Any(c => " ^~<>=|*x".Contains(c));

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
