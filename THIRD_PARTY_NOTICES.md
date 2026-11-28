# Third-party notices

QuickSnap itself is MIT licensed (see [LICENSE](LICENSE)).

## FFmpeg

QuickSnap builds may include an `ffmpeg` executable (in `QuickSnap.app/Contents/Resources/ffmpeg`)
that the AI-edit tools run as a separate program. It is not part of this repository and isn't
linked into QuickSnap.

FFmpeg is licensed under the GNU Lesser General Public License (LGPL) version 2.1 or later. Builds
that enable GPL components (such as libx264) are licensed under the GNU General Public License
(GPL) version 2 or later instead. The license of the bundled binary ships next to it in
`Contents/Resources` (`ffmpeg-LICENSE*` / `ffmpeg-COPYING*`), and its source code is available
from <https://ffmpeg.org/download.html>. FFmpeg is a trademark of Fabrice Bellard.

If no ffmpeg is bundled, QuickSnap uses one from your `PATH` (for example `brew install ffmpeg`).
