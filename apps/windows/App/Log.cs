using System.IO;

namespace QuickSnap;

/// A small log at %LOCALAPPDATA%\QuickSnap\quicksnap.log, for the things that otherwise fail silently.
static class Log
{
    private static readonly Lock Gate = new();
    private static string FilePath => Path.Combine(ACPRegistry.SupportDir, "quicksnap.log");

    public static void Write(string message)
    {
        System.Diagnostics.Trace.WriteLine($"QuickSnap: {message}");
        try
        {
            lock (Gate)
            {
                Directory.CreateDirectory(ACPRegistry.SupportDir);
                // Start over rather than grow forever.
                if (File.Exists(FilePath) && new FileInfo(FilePath).Length > 1024 * 1024) File.Delete(FilePath);
                File.AppendAllText(FilePath, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} {message}{Environment.NewLine}");
            }
        }
        catch { }
    }
}
