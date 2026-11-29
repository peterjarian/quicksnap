#!/bin/bash
# Builds the ffmpeg that QuickSnap.app bundles for AI edits into vendor/ffmpeg/, where the app
# build (scripts/bundle-ffmpeg.sh) picks it up. Usage: scripts/build-ffmpeg.sh
#
# The result is a universal (arm64 + x86_64), LGPL-only ffmpeg that links nothing but macOS system
# libraries and frameworks, so it runs on any Mac with macOS 15 or later. It's built from a pinned
# release tarball (checked against its SHA-256) with everything disabled except what the AI-edit
# tools need, plus a general set of filters for the raw `ffmpeg` tool. No Homebrew needed: x86_64
# is built without nasm, so that slice has no hand-written x86 assembly (C and inline asm only).
#
# GPL-only parts (boxblur, delogo, eq, libx264, ...) are left out on purpose: FFmpeg.defaultVideoCodec
# uses h264_videotoolbox when libx264 isn't there, and the blur tool uses gblur.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=9.1
SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
URL="https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
MIN_MACOS=15.0
WORK=build.noindex/ffmpeg   # gitignored scratch space
OUT=vendor/ffmpeg

# Components. Inputs are QuickSnap's own PNG screenshots and H.264/AAC MP4 recordings; outputs are
# PNG and MP4. The rest is so the model's own ffmpeg commands (formats, codecs, filters) mostly work.
DECODERS="h264 hevc png apng mjpeg gif webp aac alac mp3float pcm_s16le pcm_s16be pcm_s24le pcm_f32le"
ENCODERS="h264_videotoolbox hevc_videotoolbox png apng mjpeg gif aac pcm_s16le"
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

# $* is unquoted on purpose: each argument is a space-separated list of component names.
# shellcheck disable=SC2048
enable_list() { local kind=$1; shift; for c in $*; do printf -- "--enable-%s=%s " "$kind" "$c"; done; }

# --- Source ---------------------------------------------------------------------------------------
mkdir -p "$WORK"
TARBALL="$WORK/ffmpeg-$VERSION.tar.xz"
if [ ! -f "$TARBALL" ] || [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" != "$SHA256" ]; then
  echo "Downloading $URL"
  curl -fL --proto '=https' --tlsv1.2 -o "$TARBALL.part" "$URL"
  mv "$TARBALL.part" "$TARBALL"
fi
GOT="$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)"
if [ "$GOT" != "$SHA256" ]; then
  echo "error: SHA-256 mismatch for $TARBALL" >&2
  echo "       expected $SHA256" >&2
  echo "       got      $GOT" >&2
  exit 1
fi
SRC="$WORK/ffmpeg-$VERSION"
rm -rf "$SRC" && tar -xJf "$TARBALL" -C "$WORK"
SRC="$(cd "$SRC" && pwd)"

# --- Build one slice per architecture -------------------------------------------------------------
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CC=/usr/bin/clang   # the xcrun shim, so configure's host-compiler checks find the SDK too
HOST_ARCH="$(uname -m)"
JOBS="$(sysctl -n hw.ncpu)"
export MACOSX_DEPLOYMENT_TARGET=$MIN_MACOS

build_slice() {
  local arch=$1 ffarch=$1 extra=()
  [ "$arch" = arm64 ] && ffarch=aarch64
  [ "$arch" = x86_64 ] && extra+=(--disable-x86asm)   # needs nasm, which macOS doesn't ship
  [ "$arch" != "$HOST_ARCH" ] && extra+=(--enable-cross-compile)
  local dir="$WORK/build-$arch"
  rm -rf "$dir" && mkdir -p "$dir"
  echo "Configuring ffmpeg $VERSION for $arch"
  # shellcheck disable=SC2046
  (cd "$dir" && "$SRC/configure" \
    --arch="$ffarch" --target-os=darwin --cc="$CC" --sysroot="$SDK" \
    --extra-cflags="-arch $arch -mmacosx-version-min=$MIN_MACOS" \
    --extra-ldflags="-arch $arch -mmacosx-version-min=$MIN_MACOS" \
    --extra-version=quicksnap \
    --disable-everything --disable-autodetect --disable-doc --disable-debug \
    --disable-ffplay --disable-ffprobe --disable-avdevice --disable-network \
    --enable-static --disable-shared \
    --enable-zlib --enable-videotoolbox \
    $(enable_list decoder "$DECODERS") $(enable_list encoder "$ENCODERS") \
    $(enable_list demuxer "$DEMUXERS") $(enable_list muxer "$MUXERS") \
    $(enable_list parser "$PARSERS") $(enable_list bsf "$BSFS") $(enable_list protocol "$PROTOCOLS") \
    $(enable_list filter "$VIDEO_FILTERS $AUDIO_FILTERS $SOURCE_FILTERS") \
    ${extra[@]+"${extra[@]}"} > configure.log) || { tail -30 "$dir/configure.log"; tail -30 "$dir/ffbuild/config.log"; exit 1; }
  if grep -q 'did not match anything' "$dir/configure.log"; then
    echo "error: unknown component names in the lists above:" >&2; grep 'did not match anything' "$dir/configure.log" >&2; exit 1
  fi
  grep -q '^License: LGPL version 2.1 or later' "$dir/configure.log" \
    || { echo "error: $arch build isn't LGPL 2.1+:" >&2; grep '^License' "$dir/configure.log" >&2; exit 1; }
  # A filter asked for but not built (e.g. one that turned out GPL-only) is a mistake in the lists above.
  for f in $VIDEO_FILTERS $AUDIO_FILTERS $SOURCE_FILTERS; do
    grep -q "^#define CONFIG_$(echo "$f" | tr a-z A-Z)_FILTER 1" "$dir/config_components.h" \
      || { echo "error: filter $f isn't enabled for $arch" >&2; exit 1; }
  done
  for e in $ENCODERS; do
    grep -q "^#define CONFIG_$(echo "$e" | tr a-z A-Z)_ENCODER 1" "$dir/config_components.h" \
      || { echo "error: encoder $e isn't enabled for $arch" >&2; exit 1; }
  done
  echo "Building ffmpeg $VERSION for $arch"
  make -C "$dir" -j"$JOBS" ffmpeg > "$dir/make.log" 2>&1 || { tail -40 "$dir/make.log"; exit 1; }
}

build_slice arm64
build_slice x86_64

# --- Combine, check, install ----------------------------------------------------------------------
mkdir -p "$OUT"
rm -f "$OUT"/ffmpeg "$OUT"/LICENSE* "$OUT"/COPYING*
lipo -create "$WORK/build-arm64/ffmpeg" "$WORK/build-x86_64/ffmpeg" -output "$OUT/ffmpeg"
strip -x "$OUT/ffmpeg"
chmod 755 "$OUT/ffmpeg"

for arch in arm64 x86_64; do
  # Only the OS: /usr/lib and /System/Library. Anything else (Homebrew, MacPorts) won't be on users' Macs.
  BAD="$(otool -L -arch "$arch" "$OUT/ffmpeg" | tail -n +2 | awk '{ print $1 }' | grep -Ev '^(/usr/lib/|/System/Library/)' || true)"
  [ -z "$BAD" ] || { echo "error: the $arch slice links non-system libraries:" >&2; echo "$BAD" >&2; exit 1; }
  MINOS="$(otool -l -arch "$arch" "$OUT/ffmpeg" | awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; exit }')"
  [ "$MINOS" = "$MIN_MACOS" ] || { echo "error: the $arch slice targets macOS $MINOS, not $MIN_MACOS" >&2; exit 1; }
done
if "$OUT/ffmpeg" -hide_banner -buildconf | grep -Eq -- '--enable-(gpl|nonfree|version3)'; then
  echo "error: ffmpeg was configured with GPL, nonfree or (L)GPLv3 parts" >&2; exit 1
fi

# FFmpeg's license ships next to the binary; bundle-ffmpeg.sh copies it into the app as ffmpeg-<name>.
cp "$SRC/LICENSE.md" "$SRC/COPYING.LGPLv2.1" "$OUT/"

echo
lipo -info "$OUT/ffmpeg"
"$OUT/ffmpeg" -hide_banner -version | head -1
echo "Size: $(du -h "$OUT/ffmpeg" | cut -f1)"
echo "Built $OUT/ffmpeg (source: $URL)"
