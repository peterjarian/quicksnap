#!/bin/bash
# Builds the ffmpeg.exe that QuickSnap for Windows bundles for AI edits into vendor/ffmpeg/<arch>, where
# build.ps1 picks it up. Usage: scripts/build-ffmpeg.sh [x64|arm64 ...]   (default: both)
#
# Runs on macOS or Linux (on Windows, inside WSL): it cross-compiles with llvm-mingw, which it
# downloads. The result is an LGPL-only ffmpeg.exe with the same components as the Mac one
# (apps/macos/scripts/build-ffmpeg.sh), with Windows' own Media Foundation H.264/HEVC encoders in
# place of VideoToolbox, linking nothing but DLLs that come with Windows 10 and later. Everything
# is a pinned release, checked against its SHA-256. Like the Mac x86_64 slice, it's built without
# hand-written x86 assembly, so no nasm is needed.
#
# GPL-only parts (boxblur, delogo, eq, libx264, ...) are left out on purpose: FFmpeg.DefaultVideoCodec
# uses h264_mf when libx264 isn't there, and the blur tool uses gblur.
set -euo pipefail
cd "$(dirname "$0")/.."

FFMPEG_VERSION=9.1
FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"

ZLIB_VERSION=1.4
ZLIB_SHA256=4f11c512053d7bab8d9e9b89bde3575add3e4c50a383b42ef6cb837035fc5a7c
ZLIB_URL="https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.xz"

LLVM_MINGW_VERSION=20261117
case "$(uname -s)-$(uname -m)" in
  Darwin-*)
    LLVM_MINGW_HOST=macos-universal
    LLVM_MINGW_SHA256=98d340bbb8d46b09ad6886ffba88bd9d5415e131c316de48e6bd7647377446aa ;;
  Linux-x86_64)
    LLVM_MINGW_HOST=ubuntu-22.04-x86_64
    LLVM_MINGW_SHA256=e7a15a49a2ea95e9f3d8a9d0cfabe5052a4b10fb4777cc54de5a8c27b64bb701 ;;
  Linux-aarch64)
    LLVM_MINGW_HOST=ubuntu-22.04-aarch64
    LLVM_MINGW_SHA256=6d9442ead9ace3b3e4c3389bfef69f93f873305e0705e6cc60978ac895320872 ;;
  *) echo "error: build-ffmpeg.sh runs on macOS or Linux (on Windows, in WSL)" >&2; exit 1 ;;
esac
LLVM_MINGW="llvm-mingw-$LLVM_MINGW_VERSION-ucrt-$LLVM_MINGW_HOST"
LLVM_MINGW_URL="https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$LLVM_MINGW.tar.xz"

WORK=build/ffmpeg-src   # gitignored scratch space
OUT=vendor/ffmpeg

# Components: the Mac lists, so the model's ffmpeg commands work the same on both. Inputs are
# QuickSnap's own PNG screenshots and H.264/AAC MP4 recordings; outputs are PNG and MP4.
DECODERS="h264 hevc png apng mjpeg gif webp aac alac mp3float pcm_s16le pcm_s16be pcm_s24le pcm_f32le"
ENCODERS="h264_mf hevc_mf png apng mjpeg gif aac pcm_s16le"
DEMUXERS="mov image2 image_png_pipe image_jpeg_pipe image_webp_pipe gif apng wav aac mp3"
MUXERS="mov mp4 ipod image2 gif apng adts wav null"
PARSERS="h264 hevc aac png mjpeg gif webp mpegaudio"
BSFS="aac_adtstoasc h264_mp4toannexb hevc_mp4toannexb extract_extradata null"
PROTOCOLS="file"
VIDEO_FILTERS="
  null copy format setpts settb setsar setdar setrange setparams fps framerate trim select loop tpad reverse
  split overlay hstack vstack xstack concat blend tile thumbnail
  crop scale pad transpose hflip vflip rotate zoompan
  drawbox drawgrid gblur avgblur unsharp pixelize vignette edgedetect convolution deband
  hue colorlevels colorchannelmixer colorbalance colorcontrast colorcorrect colortemperature curves
  exposure vibrance monochrome negate lut lutrgb lutyuv geq chromakey colorkey alphaextract alphamerge
  fade xfade palettegen paletteuse"
AUDIO_FILTERS="
  anull aformat aresample asetpts atrim asplit areverse aloop adelay apad
  volume afade acrossfade amix amerge pan atempo highpass lowpass silenceremove loudnorm"
SOURCE_FILTERS="color nullsrc anullsrc"

# What ffmpeg.exe may import: the C runtime (UCRT, part of Windows 10) and Windows' own DLLs.
SYSTEM_DLLS='^(api-ms-win-[a-z0-9-]+|kernel32|user32|advapi32|ole32|oleaut32|shell32|shlwapi|bcrypt|ws2_32|psapi|mfplat|mf|mfuuid|propsys|strmiids|evr|secur32|gdi32|ucrtbase)\.dll$'

ARCHES=("$@")
[ ${#ARCHES[@]} -gt 0 ] || ARCHES=(x64 arm64)
for arch in "${ARCHES[@]}"; do
  [[ "$arch" == x64 || "$arch" == arm64 ]] || { echo "error: unknown architecture $arch (x64 or arm64)" >&2; exit 1; }
done

# $* is unquoted on purpose: each argument is a space-separated list of component names.
# shellcheck disable=SC2048
enable_list() { local kind=$1; shift; for c in $*; do printf -- "--enable-%s=%s " "$kind" "$c"; done; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fetch <url> <sha256>: downloads into $WORK once and checks it; prints the file's path.
fetch() {
  local url=$1 want=$2 file
  file="$WORK/$(basename "$url")"
  if [ ! -f "$file" ] || [ "$(sha256 "$file")" != "$want" ]; then
    echo "Downloading $url" >&2
    curl -fsSL --proto '=https' --tlsv1.2 -o "$file.part" "$url"
    mv "$file.part" "$file"
  fi
  local got
  got="$(sha256 "$file")"
  if [ "$got" != "$want" ]; then
    printf 'error: SHA-256 mismatch for %s\n       expected %s\n       got      %s\n' "$file" "$want" "$got" >&2
    exit 1
  fi
  echo "$file"
}

JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)"
mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd)"

# --- Sources and toolchain ------------------------------------------------------------------------
FFMPEG_TARBALL="$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")"
ZLIB_TARBALL="$(fetch "$ZLIB_URL" "$ZLIB_SHA256")"
LLVM_MINGW_TARBALL="$(fetch "$LLVM_MINGW_URL" "$LLVM_MINGW_SHA256")"

if [ ! -x "$WORK/$LLVM_MINGW/bin/clang" ]; then
  echo "Unpacking $LLVM_MINGW"
  rm -rf "${WORK:?}/$LLVM_MINGW" && tar -xJf "$LLVM_MINGW_TARBALL" -C "$WORK"
fi
export PATH="$WORK/$LLVM_MINGW/bin:$PATH"

SRC="$WORK/ffmpeg-$FFMPEG_VERSION"
rm -rf "$SRC" && tar -xJf "$FFMPEG_TARBALL" -C "$WORK"

# --- Build one architecture -----------------------------------------------------------------------
build_arch() {
  local arch=$1 triple ffarch
  case "$arch" in
    x64)   triple=x86_64-w64-mingw32;  ffarch=x86_64 ;;
    arm64) triple=aarch64-w64-mingw32; ffarch=aarch64 ;;
  esac
  local dir="$WORK/build-$arch" zlib="$WORK/zlib-$arch"

  # zlib, for PNG: a static library built with the same compiler.
  echo "Building zlib $ZLIB_VERSION for $arch"
  rm -rf "$zlib" "$WORK/zlib-$ZLIB_VERSION" && tar -xJf "$ZLIB_TARBALL" -C "$WORK" && mv "$WORK/zlib-$ZLIB_VERSION" "$zlib"
  make -C "$zlib" -f win32/Makefile.gcc -j"$JOBS" libz.a \
    CC="$triple-clang" AR="$triple-ar" RC="$triple-windres" STRIP="$triple-strip" CFLAGS="-O2" > "$zlib/make.log" 2>&1 \
    || { tail -30 "$zlib/make.log"; exit 1; }

  rm -rf "$dir" && mkdir -p "$dir"
  echo "Configuring ffmpeg $FFMPEG_VERSION for $arch"
  # shellcheck disable=SC2046
  (cd "$dir" && "$SRC/configure" \
    --enable-cross-compile --target-os=mingw32 --arch="$ffarch" \
    --cross-prefix="$triple-" --cc="$triple-clang" --cxx="$triple-clang++" --pkg-config=false \
    --extra-cflags="-I$zlib" --extra-ldflags="-L$zlib" \
    --extra-version=quicksnap \
    --disable-everything --disable-autodetect --disable-doc --disable-debug \
    --disable-ffplay --disable-ffprobe --disable-avdevice --disable-network --disable-x86asm \
    --enable-static --disable-shared \
    --enable-w32threads --enable-zlib --enable-mediafoundation \
    $(enable_list decoder "$DECODERS") $(enable_list encoder "$ENCODERS") \
    $(enable_list demuxer "$DEMUXERS") $(enable_list muxer "$MUXERS") \
    $(enable_list parser "$PARSERS") $(enable_list bsf "$BSFS") $(enable_list protocol "$PROTOCOLS") \
    $(enable_list filter "$VIDEO_FILTERS $AUDIO_FILTERS $SOURCE_FILTERS") \
    > configure.log) || { tail -30 "$dir/configure.log"; tail -30 "$dir/ffbuild/config.log"; exit 1; }
  if grep -q 'did not match anything' "$dir/configure.log"; then
    echo "error: unknown component names in the lists above:" >&2; grep 'did not match anything' "$dir/configure.log" >&2; exit 1
  fi
  grep -q '^License: LGPL version 2.1 or later' "$dir/configure.log" \
    || { echo "error: $arch build isn't LGPL 2.1+:" >&2; grep '^License' "$dir/configure.log" >&2; exit 1; }
  # A component asked for but not built (one that turned out GPL-only, or whose dependency is missing)
  # is a mistake in the lists above.
  for f in $VIDEO_FILTERS $AUDIO_FILTERS $SOURCE_FILTERS; do
    grep -q "^#define CONFIG_$(echo "$f" | tr a-z A-Z)_FILTER 1" "$dir/config_components.h" \
      || { echo "error: filter $f isn't enabled for $arch" >&2; exit 1; }
  done
  for e in $ENCODERS; do
    grep -q "^#define CONFIG_$(echo "$e" | tr a-z A-Z)_ENCODER 1" "$dir/config_components.h" \
      || { echo "error: encoder $e isn't enabled for $arch" >&2; exit 1; }
  done
  for d in $DECODERS; do
    grep -q "^#define CONFIG_$(echo "$d" | tr a-z A-Z)_DECODER 1" "$dir/config_components.h" \
      || { echo "error: decoder $d isn't enabled for $arch" >&2; exit 1; }
  done
  echo "Building ffmpeg $FFMPEG_VERSION for $arch"
  make -C "$dir" -j"$JOBS" ffmpeg.exe > "$dir/make.log" 2>&1 || { tail -40 "$dir/make.log"; exit 1; }

  local dest="$OUT/$arch"
  rm -rf "$dest" && mkdir -p "$dest"
  "$triple-strip" -o "$dest/ffmpeg.exe" "$dir/ffmpeg.exe"

  # Only DLLs every Windows 10 PC has; anything else (libwinpthread, libc++) would be missing on users' PCs.
  local bad
  bad="$(llvm-readobj --coff-imports "$dest/ffmpeg.exe" | sed -n 's/^ *Name: \(.*\.dll\)$/\1/Ip' | sort -u \
    | grep -Eiv "$SYSTEM_DLLS" || true)"
  [ -z "$bad" ] || { echo "error: ffmpeg.exe ($arch) imports DLLs Windows doesn't ship:" >&2; echo "$bad" >&2; exit 1; }

  # FFmpeg's license ships next to the binary; the build copies it into the app as ffmpeg-<name>.
  cp "$SRC/LICENSE.md" "$dest/ffmpeg-LICENSE.md"
  cp "$SRC/COPYING.LGPLv2.1" "$dest/ffmpeg-COPYING.LGPLv2.1"
  echo "Built $dest/ffmpeg.exe ($(du -h "$dest/ffmpeg.exe" | cut -f1))"
}

for arch in "${ARCHES[@]}"; do build_arch "$arch"; done
echo "Source: $FFMPEG_URL"
