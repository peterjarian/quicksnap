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

### On Windows

Windows builds bundle `ffmpeg.exe` (next to `quicksnap.exe`) when `apps/windows/scripts/get-ffmpeg.ps1`
was run before building. It's an unmodified LGPL build of **FFmpeg 8.1** from the
[BtbN/FFmpeg-Builds](https://github.com/BtbN/FFmpeg-Builds) project (release
`autobuild-2026-10-31-12-59`, the `lgpl` variant, checked against its SHA-256), licensed under the
LGPL version 2.1 or later. Its license ships next to it (`ffmpeg-LICENSE.txt`), `ffmpeg -buildconf`
prints its build configuration, and that project's repository has the build scripts and the sources
of everything linked into it.

## SharpVectors

The Windows app uses [SharpVectors](https://github.com/ElinamLLC/SharpVectors) to draw the agents'
SVG icons. It's licensed under the BSD 3-Clause License:

> Copyright (c) 2010 - 2026, Elinam LLC. All rights reserved.
>
> Redistribution and use in source and binary forms, with or without modification, are permitted
> provided that the following conditions are met:
>
> 1. Redistributions of source code must retain the above copyright notice, this list of conditions
>    and the following disclaimer.
> 2. Redistributions in binary form must reproduce the above copyright notice, this list of
>    conditions and the following disclaimer in the documentation and/or other materials provided
>    with the distribution.
> 3. Neither the name of the copyright holder nor the names of its contributors may be used to
>    endorse or promote products derived from this software without specific prior written
>    permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR
> IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND
> FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR
> CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
> DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
> DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER
> IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF
> THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
