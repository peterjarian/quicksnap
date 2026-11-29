using System.IO;
using System.Windows.Media.Imaging;
using Windows.Media.Editing;
using Windows.Storage;

namespace QuickSnap;

/// Reading recordings with Windows' own media stack (no ffmpeg needed).
static class VideoOps
{
    public sealed class VideoError(string message) : Exception(message);

    public readonly record struct Info(int Width, int Height, double Duration);

    private static async Task<MediaClip> Clip(string path)
    {
        var file = await StorageFile.GetFileFromPathAsync(path);
        return await MediaClip.CreateFromFileAsync(file);
    }

    public static async Task<Info> GetInfo(string path)
    {
        try
        {
            var clip = await Clip(path).ConfigureAwait(false);
            var video = clip.GetVideoEncodingProperties();
            if (video.Width == 0 || video.Height == 0) throw new VideoError("The recording has no video track.");
            return new Info((int)video.Width, (int)video.Height, clip.OriginalDuration.TotalSeconds);
        }
        catch (VideoError) { throw; }
        catch (Exception e) { throw new VideoError($"Couldn't read the recording: {e.Message}"); }
    }

    public static async Task<BitmapSource?> Frame(string path, double seconds)
    {
        try
        {
            var clip = await Clip(path).ConfigureAwait(false);
            var video = clip.GetVideoEncodingProperties();
            var composition = new MediaComposition();
            composition.Clips.Add(clip);
            // Just short of the end at most: there's no frame at the exact duration.
            var last = Math.Max(clip.OriginalDuration.TotalSeconds - 0.05, 0);
            var time = TimeSpan.FromSeconds(Math.Clamp(seconds, 0, last));
            using var stream = await composition.GetThumbnailAsync(time, (int)video.Width, (int)video.Height, VideoFramePrecision.NearestFrame);
            using var input = stream.AsStreamForRead();
            using var memory = new MemoryStream();
            await input.CopyToAsync(memory).ConfigureAwait(false);
            return ImageOps.Decode(memory.ToArray());
        }
        catch { return null; }
    }

    /// Evenly spaced frames, with their timestamps, for showing a video to a model.
    public static async Task<List<(double Time, BitmapSource Image)>> SampleFrames(string path, double duration, int count = 4)
    {
        var frames = new List<(double, BitmapSource)>();
        for (var i = 0; i < count; i++)
        {
            var t = count == 1 ? 0 : duration * i / (count - 1) * 0.98;
            if (await Frame(path, t).ConfigureAwait(false) is { } img) frames.Add((t, img));
        }
        return frames;
    }

    /// Runs async media work to completion from a thread that mustn't run it itself (the MCP loop).
    public static T Wait<T>(Func<Task<T>> work) => Task.Run(work).GetAwaiter().GetResult();
}
