using System.Collections.Specialized;
using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Media.Imaging;

namespace QuickSnap;

/// One capture shown in the popup: the current image or video, its undo history,
/// and the clipboard / file it is mirrored to. UI thread only.
sealed class CaptureSession
{
    public enum PhaseKind
    {
        /// The shortcut is still held and may turn into a recording.
        Holding,
        Recording,
        FinishingRecording,
        Ready,
        Failed,
    }

    /// Either an image or the path of a video.
    private sealed record Content(BitmapSource? Image, string? Video);

    /// Raised after anything the popup shows has changed.
    public event Action? Changed;
    /// Raised before the video file is replaced or removed: whoever is playing it has to let go of it.
    public event Action? ReleaseVideo;

    public PhaseKind Phase { get; private set; }
    /// When the hold or the recording began.
    public DateTime Since { get; private set; }
    public BitmapSource? Preview { get; private set; }
    public string Info { get; private set; } = "";
    public bool Busy { get; private set; }
    public string? Message { get; private set; }
    public string? ErrorMessage { get; private set; }
    /// The error behind `ErrorMessage`, so the popup can offer the right fix.
    public Exception? LastError { get; private set; }
    public bool Copied { get; private set; }
    /// Goes up after an AI edit finishes (success or not), so the popup lingers a little longer.
    public int EditCount { get; private set; }
    /// Goes up whenever the content is replaced, so views (like the video player) reload.
    public int ContentVersion { get; private set; }
    public string FilePath { get; private set; }
    /// The capture is on disk at `FilePath` (it isn't yet right after a screenshot, or if saving failed).
    public bool Saved { get; private set; }
    public string LastInstruction { get; private set; } = "";

    private string prompt = "";
    public string Prompt
    {
        get => prompt;
        set { if (prompt != value) { prompt = value; Changed?.Invoke(); } }
    }

    private Content? content;
    private readonly List<Content> history = [];
    private readonly Settings settings = Settings.Shared;
    /// One change at a time: an AI edit, a crop or an undo.
    private bool operating;
    private bool discarded;
    /// Counts sessions, so a slow save of an older capture doesn't take the clipboard back from a newer one.
    private static int newestSession;
    private readonly int number = ++newestSession;
    /// One write to the capture's file at a time (the first save and an early edit can overlap).
    private readonly SemaphoreSlim writing = new(1);

    public string? VideoPath => content?.Video;
    public bool IsVideo => content?.Video != null;
    public bool HasContent => content != null;
    public bool CanUndo => history.Count > 0 && !operating;
    public bool CanEdit => content != null && !operating;

    public CaptureSession(BitmapSource image)
    {
        Phase = PhaseKind.Ready;
        FilePath = NewFilePath("Screenshot", "png");
        // Show the preview right away; encoding and saving follow.
        Preview = image;
        content = new Content(image, null);
        _ = Set(content, recordHistory: false);
    }

    private CaptureSession(PhaseKind phase, DateTime since, string path)
    {
        Phase = phase;
        Since = since;
        FilePath = path;
    }

    /// A holding session has no file yet; `BeginRecording` gives it one.
    public static CaptureSession Holding(DateTime since) => new(PhaseKind.Holding, since, "");
    public static CaptureSession RecordingTo(string path) => new(PhaseKind.Recording, DateTime.Now, path);

    /// Turns a holding session into a recording one.
    public void BeginRecording(string path)
    {
        FilePath = path;
        SetPhase(PhaseKind.Recording, DateTime.Now);
    }

    public void SetPhase(PhaseKind phase, DateTime? since = null)
    {
        Phase = phase;
        if (since is { } s) Since = s;
        Changed?.Invoke();
    }

    public static string NewFilePath(string kind, string ext)
    {
        var stamp = DateTime.Now.ToString("yyyy-MM-dd 'at' HH.mm.ss", CultureInfo.InvariantCulture);
        var folder = Settings.Shared.CapturesFolder;
        // Two captures within the same second must not share a file, so the name is claimed
        // right away by creating it (empty until the capture is written).
        for (var n = 1; n < 100; n++)
        {
            var path = Path.Combine(folder, n == 1 ? $"{kind} {stamp}.{ext}" : $"{kind} {stamp} ({n}).{ext}");
            try
            {
                using (new FileStream(path, FileMode.CreateNew)) { }
                return path;
            }
            catch (IOException) when (File.Exists(path)) { }
            catch { return path; } // an unwritable folder is reported when the capture is saved
        }
        return Path.Combine(folder, $"{kind} {stamp} {Guid.NewGuid():N}.{ext}");
    }

    // MARK: Content changes

    public async Task FinishRecording(string path)
    {
        FilePath = path;
        await Set(new Content(null, path), recordHistory: false);
        SetPhase(PhaseKind.Ready);
    }

    public void Fail(Exception error)
    {
        ErrorMessage = error.Message;
        LastError = error;
        SetPhase(PhaseKind.Failed);
    }

    public void DismissError()
    {
        ErrorMessage = null;
        LastError = null;
        Changed?.Invoke();
    }

    /// Replaces the content, writes it to disk and copies it to the clipboard.
    /// Throws (leaving the content as it was) if a recording's file can't be replaced.
    private async Task Set(Content next, bool recordHistory)
    {
        if (next.Video is { } source && !SamePath(source, FilePath))
        {
            // The file comes first: only once it's in place does the session point at it.
            ReleaseVideo?.Invoke();
            try { await ReplaceFile(source, FilePath); }
            catch (Exception e)
            {
                Changed?.Invoke(); // lets the popup pick the video up again
                throw AIError.Failed($"Couldn't replace the recording: {e.Message}");
            }
            next = new Content(null, FilePath); // `source` may be a temporary file
        }
        if (recordHistory && content != null) history.Add(content);
        content = next;
        ContentVersion++;
        Copied = false;
        if (next.Image is { } img)
        {
            Preview = img;
            Info = $"{img.PixelWidth}×{img.PixelHeight}";
            Saved = false; // this version isn't on disk yet
            Changed?.Invoke();
            var path = FilePath;
            byte[]? png = null;
            await writing.WaitAsync();
            try
            {
                png = await Task.Run(() => ImageOps.Png(img));
                if (!ReferenceEquals(content?.Image, img)) return; // replaced while encoding
                await File.WriteAllBytesAsync(path, png);
                Saved = true;
            }
            catch (Exception e)
            {
                if (!ReferenceEquals(content?.Image, img)) return;
                try { if (new FileInfo(path).Length == 0) File.Delete(path); } catch { } // the empty file that claimed the name
                ErrorMessage = $"Couldn't save the screenshot: {e.Message}";
                LastError = null;
            }
            finally
            {
                writing.Release();
            }
            if (png != null && number == newestSession) CopyImage(img, png);
        }
        else
        {
            Saved = true;
            try
            {
                var info = await VideoOps.GetInfo(FilePath);
                Info = $"{info.Width}×{info.Height} · {Json.F(info.Duration, 1)}s";
            }
            catch { }
            Preview = await VideoOps.Frame(FilePath, 0);
            if (number == newestSession) CopyFile();
        }
        Changed?.Invoke();
    }

    private static bool SamePath(string a, string b) =>
        string.Equals(Path.GetFullPath(a), Path.GetFullPath(b), StringComparison.OrdinalIgnoreCase);

    /// Puts a copy of `source` in `dest`'s place, off the UI thread. The copy is made next to
    /// `dest` first and swapped in whole, so a failure leaves the old file as it was; the swap
    /// waits a moment for a video player to let go of the old file.
    private static Task ReplaceFile(string source, string dest) => Task.Run(async () =>
    {
        var staged = dest + ".new";
        try
        {
            File.Copy(source, staged, overwrite: true);
            for (var attempt = 0; ; attempt++)
            {
                try
                {
                    File.Move(staged, dest, overwrite: true);
                    return;
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException && attempt < 15)
                {
                    await Task.Delay(100);
                }
            }
        }
        finally
        {
            TryDelete(staged);
        }
    });

    public void CopyToClipboard()
    {
        if (content?.Image is { } img) CopyImage(img, ImageOps.Png(img));
        else if (content?.Video != null) CopyFile();
    }

    private void CopyImage(BitmapSource image, byte[] png)
    {
        // As a plain bitmap for every app, and as PNG for the ones that prefer it.
        var data = new DataObject();
        data.SetImage(image);
        data.SetData("PNG", new MemoryStream(png));
        SetClipboard(data);
    }

    private void CopyFile()
    {
        var data = new DataObject();
        data.SetFileDropList(new StringCollection { FilePath });
        SetClipboard(data);
    }

    private void SetClipboard(DataObject data)
    {
        // Another program can hold the clipboard for a moment; try a few times.
        for (var attempt = 0; attempt < 4; attempt++)
        {
            try
            {
                Clipboard.SetDataObject(data, copy: true);
                Copied = true;
                Changed?.Invoke();
                return;
            }
            catch
            {
                Thread.Sleep(40);
            }
        }
    }

    public void Undo()
    {
        if (!CanUndo) return;
        var previous = history[^1];
        Run(null, async () =>
        {
            await Set(previous, recordHistory: false);
            history.Remove(previous);
            // A recording's earlier version was a private copy; it's back in place now.
            if (previous.Video is { } backup && !SamePath(backup, FilePath)) TryDelete(backup);
            return "Undone.";
        });
    }

    /// The popup is gone: remove the undo copies of a recording (once any running edit has finished).
    public void Discard()
    {
        discarded = true;
        if (operating) return;
        foreach (var old in history)
            if (old.Video is { } backup && !SamePath(backup, FilePath)) TryDelete(backup);
        history.Clear();
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); } catch { }
    }

    // MARK: Editing

    /// Crops to a rectangle given in 0...1 of the image's width and height.
    public void Crop(RectD unit)
    {
        if (!CanEdit) return;
        Run("Cropping…", async () =>
        {
            if (content?.Image is { } img)
            {
                var cropped = await Task.Run(() => ImageOps.CropNormalized(img, unit));
                await Set(new Content(cropped, null), recordHistory: true);
            }
            return "Cropped.";
        });
    }

    public void SubmitPrompt()
    {
        var instruction = Prompt.Trim();
        if (instruction.Length == 0 || !CanEdit) return;
        LastInstruction = instruction;
        var (provider, model, path) = (settings.Provider, settings.Model, settings.PathOverride);
        Run("Editing…", async () =>
        {
            var input = await CurrentFile();
            try
            {
                var result = await Task.Run(() => AIEditor.Edit(instruction, input, provider, model, path));
                try
                {
                    if (result.Output is { } output) await Adopt(output);
                }
                finally
                {
                    result.CleanUp();
                }
                prompt = "";
                return result.Message;
            }
            finally
            {
                if (!IsVideo) TryDelete(input);
            }
        });
    }

    public void Retry()
    {
        if (LastInstruction.Length == 0) return;
        Prompt = LastInstruction;
        SubmitPrompt();
    }

    /// Runs one change. `label`: shown while it runs, as AI-style activity; null for a quiet one (undo).
    private async void Run(string? label, Func<Task<string>> work)
    {
        if (operating) return;
        operating = true;
        Busy = label != null;
        ErrorMessage = null;
        LastError = null;
        if (label != null) Message = label;
        Changed?.Invoke();
        try
        {
            Message = await work();
        }
        catch (Exception e)
        {
            Message = null;
            ErrorMessage = e.Message;
            LastError = e;
        }
        operating = false;
        Busy = false;
        if (label != null) EditCount++;
        if (discarded) Discard();
        Changed?.Invoke();
    }

    private static string TempFile(string ext)
    {
        var dir = Path.Combine(Path.GetTempPath(), "quicksnap");
        Directory.CreateDirectory(dir);
        return Path.Combine(dir, $"{Guid.NewGuid():N}.{ext}");
    }

    /// The current content as a file the AI edit can read.
    private async Task<string> CurrentFile()
    {
        if (content?.Image is { } img)
        {
            var path = TempFile("png");
            await File.WriteAllBytesAsync(path, await Task.Run(() => ImageOps.Png(img)));
            return path;
        }
        return content?.Video ?? throw AIError.Failed("Nothing to edit yet.");
    }

    /// Takes the AI's edited file as the new content (the old one stays in undo history).
    private async Task Adopt(string output)
    {
        if (content?.Image != null)
        {
            // Decoded fully now: the edit's temporary folder is deleted right after this.
            var img = await Task.Run(() => ImageOps.Load(output)) ?? throw AIError.Failed("Couldn't read the edited image.");
            await Set(new Content(img, null), recordHistory: true);
        }
        else if (content?.Video is { } current)
        {
            // Keep the pre-edit version around for undo.
            var backup = TempFile("mp4");
            try
            {
                await Task.Run(() => File.Copy(current, backup));
                await Set(new Content(null, output), recordHistory: false);
            }
            catch { TryDelete(backup); throw; }
            history.Add(new Content(null, backup));
        }
    }
}
