# Third-party notices

QuickSnap itself is MIT licensed (see [LICENSE](LICENSE)).

## FFmpeg

QuickSnap release builds include an `ffmpeg` executable (in `QuickSnap.app/Contents/Resources/ffmpeg`)
that the AI-edit tools run as a separate program. It isn't linked into QuickSnap, and the binary
isn't part of this repository: it's built by `macos/scripts/build-ffmpeg.sh`.

The bundled ffmpeg is **FFmpeg 9.1**, built without any GPL, nonfree or external components, so it
is licensed under the GNU Lesser General Public License (LGPL) version 2.1 or later. Its license
ships next to it in `Contents/Resources` (`ffmpeg-LICENSE.md`, `ffmpeg-COPYING.LGPLv2.1`).

Its exact source code is the FFmpeg 9.1 release tarball,
<https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz> (SHA-256
`1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`), unmodified. The build
configuration is in `macos/scripts/build-ffmpeg.sh`, and `ffmpeg -buildconf` prints it.
FFmpeg is a trademark of Fabrice Bellard.

Builds made without a bundled ffmpeg use one from your `PATH` (for example `brew install ffmpeg`),
which carries its own license.

### On Windows

Windows release builds include `ffmpeg.exe` (next to `quicksnap.exe`), built by
`windows/scripts/build-ffmpeg.sh` from the same unmodified FFmpeg 9.1 tarball, with the same
LGPL-only configuration plus Windows' Media Foundation encoders. Its license ships next to it
(`ffmpeg-LICENSE.md`, `ffmpeg-COPYING.LGPLv2.1`), and `ffmpeg -buildconf` prints its configuration.
It statically links [zlib](https://zlib.net) 1.4 (zlib License), from
<https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.xz> (SHA-256
`4f11c512053d7bab8d9e9b89bde3575add3e4c50a383b42ef6cb837035fc5a7c`), and the runtime support
libraries of the [llvm-mingw](https://github.com/mstorsjo/llvm-mingw) toolchain it's compiled with
(LLVM's compiler-rt and the mingw-w64 runtime, under permissive licenses).

## Sparkle

The macOS app updates itself with [Sparkle](https://sparkle-project.org) 2.10.1, which ships inside
it as `Contents/Frameworks/Sparkle.framework`. Sparkle is licensed under the MIT License, copyright
(c) 2006-2013 Andy Matuschak and the other Sparkle authors; its full license, including the licenses
of the code it builds on, is at <https://github.com/sparkle-project/Sparkle/blob/2.10.1/LICENSE>.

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
