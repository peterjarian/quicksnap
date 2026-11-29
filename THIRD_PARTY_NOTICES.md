# Third-party notices

QuickSnap itself is MIT licensed (see [LICENSE](LICENSE)).

## FFmpeg

QuickSnap release builds include an `ffmpeg` executable (in `QuickSnap.app/Contents/Resources/ffmpeg`)
that the AI-edit tools run as a separate program. It isn't linked into QuickSnap, and the binary
isn't part of this repository: it's built by `apps/macos/scripts/build-ffmpeg.sh`.

The bundled ffmpeg is **FFmpeg 9.1**, built without any GPL, nonfree or external components, so it
is licensed under the GNU Lesser General Public License (LGPL) version 2.1 or later. Its license
ships next to it in `Contents/Resources` (`ffmpeg-LICENSE.md`, `ffmpeg-COPYING.LGPLv2.1`).

Its exact source code is the FFmpeg 9.1 release tarball,
<https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz> (SHA-256
`1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`), unmodified. The build
configuration is in `apps/macos/scripts/build-ffmpeg.sh`, and `ffmpeg -buildconf` prints it.
FFmpeg is a trademark of Fabrice Bellard.

Builds made without a bundled ffmpeg use one from your `PATH` (for example `brew install ffmpeg`),
which carries its own license.
