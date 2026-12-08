#!/usr/bin/env bash
#
# Builds a DYNAMIC LGPL libmpv.so (mpv, FFmpeg and libplacebo with Vulkan and GL; versions below) for Android
# arm64-v8a or armeabi-v7a and stages it where Quven's mobile head expects it
# (tools/libmpv/android/<abi>/), for the native Kotlin player engine.
#
# One-shot + autonomous: clones the pinned media-kit toolchain, applies the Quven delta
# (LGPL/no-x264, full LGPL decoder + demuxer + parser set, libass fontconfig,
# Android JNI + pre-34 NDK back-fill patches), adds Vulkan + Dolby Vision (shaderc + libdovi), downloads
# the SDK/NDK + sources, builds, strips, and stages the .so plus its LGPL licence text. No x86/x86_64.
# mpv renders via vo=gpu-next: gpu-context=androidvk (Vulkan) / android (OpenGL ES).
#
# Host: macOS or Linux, including WSL2 (a real Linux kernel; the toolchain does not run on plain Windows).
# Usage: tools/libmpv/build-libmpv-android.sh [--abi arm64|armv7] [--clean] [--dev-mode] [--clean-dev-cache]
#   --abi arm64|armv7   target ABI: arm64 = arm64-v8a (default), armv7 = armeabi-v7a.
#   --clean             wipe the selected work tree and rebuild from scratch.
#   --dev-mode          use tools/libmpv/.devcache/android and rebuild only mpv when deps exist.
#   --clean-dev-cache   remove tools/libmpv/.devcache/android and exit. The cache can be several GB.
# Env:
#   WORKDIR   build scratch dir (default: $TMPDIR/quven-libmpv-build) — holds the ~GB SDK/NDK.
#             in --dev-mode the default is tools/libmpv/.devcache/android and persists across runs.
#             Full command output is mirrored to $WORKDIR/build-libmpv-android.log.
#   JAVA_HOME a JDK for sdkmanager (auto-detected from PATH / java_home / Android Studio).
set -Eeuo pipefail

# Homebrew's rustup is keg-only: libdovi's cargo-c build needs it and the cargo tools on PATH.
for _rust_bin in /usr/local/opt/rustup/bin /opt/homebrew/opt/rustup/bin "$HOME/.cargo/bin"; do
  if [ -d "$_rust_bin" ]; then PATH="$_rust_bin:$PATH"; fi
done
export PATH

MEDIAKIT_REPO="https://github.com/media-kit/libmpv-android-video-build"
MEDIAKIT_SHA="1ecf5100ec0f75e1d0630f48851b85769c92eed2"
TARGET_ABI="arm64"        # selected via --abi; arm64 and armv7 map to the media-kit arch names below

# Quven mpv fork: master-snapshot base + the Android Vulkan interop / DV work. Overridable for dev
# iterations (branch quven/android-vk-interop); the default pins the milestone SHA. A SHA pin must
# be the FULL 40-char form: git fetch treats a short SHA as a ref name, which fails on fresh clones.
QUVEN_MPV_REPO="${QUVEN_MPV_REPO:-https://github.com/quventv/mpv.git}"
QUVEN_MPV_REF="${QUVEN_MPV_REF:-3f757cccbec8bf3374d5872c930ccf5a49305a94}"

# Vulkan + Dolby Vision dependency pins.
# shaderc = libplacebo's runtime SPIR-V compiler; libdovi = Dolby Vision RPU mapping (pkg-config "dovi").
LIBPLACEBO_TAG="v7.387.0"    # the oldest mpv accepts
SHADERC_TAG="v2026.5"
LIBDOVI_TAG="libdovi-3.4.0"  # libplacebo requires the "dovi" pkg-config >= 1.6.7

# The harness and its patch pin older ones; these win. V_MPV is the fork's own version, read back from the library.
V_MPV="0.42.0"
V_NDK="30.0.16248370"
V_FFMPEG="9.1"
V_HARFBUZZ="15.2.0"
V_LIBASS="0.17.5"
V_FREETYPE="2-15-0"
V_FRIBIDI="1.0.18"
V_EXPAT="R_2_11_0"
V_FONTCONFIG="2.18.4"
V_DAV1D="1.5.5"
V_LIBXML2="2.15.4"
V_LIBICONV="1.19"
V_MBEDTLS="3.6.8"           # the newest the harness's make build can take; 4.x builds with CMake only

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
PATCH="$HERE/media-kit-lgpl-mpv041.patch"
DEV_CACHE="$HERE/.devcache/android"
WORKDIR_WAS_SET=0
if [ "${WORKDIR+x}" = x ]; then
  WORKDIR_WAS_SET=1
fi
WORKDIR="${WORKDIR:-${TMPDIR:-/tmp}/quven-libmpv-build}"
CLEAN=0
DEV_MODE=0
CLEAN_DEV_CACHE=0
TEMP_FILES=()
LOG_FILE=
CURRENT_PHASE="startup"
ERROR_REPORTED=0

log() { printf '\033[1;34m==> %s\033[0m\n' "$*"; }
print_failure_context() {
  printf '  phase: %s\n' "$CURRENT_PHASE" >&2
  printf '  cwd: %s\n' "$PWD" >&2
  printf '  workdir: %s\n' "$WORKDIR" >&2
  [ -n "${SRC:-}" ] && printf '  source checkout: %s\n' "$SRC" >&2
  [ -n "${SO:-}" ] && printf '  expected artifact: %s\n' "$PWD/$SO" >&2
  [ -n "$LOG_FILE" ] && printf '  full log: %s\n' "$LOG_FILE" >&2
}
die() {
  ERROR_REPORTED=1
  trap - ERR
  printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2
  print_failure_context
  exit 1
}
on_error() {
  exit_code="$1"
  line="$2"
  command="$3"
  set +e
  trap - ERR
  [ "$ERROR_REPORTED" -eq 1 ] && exit "$exit_code"
  ERROR_REPORTED=1
  printf '\033[1;31mERROR: command failed with exit code %s\033[0m\n' "$exit_code" >&2
  printf '  line: %s\n' "$line" >&2
  printf '  command: %s\n' "$command" >&2
  print_failure_context
  exit "$exit_code"
}
cleanup_temp_files() {
  [ "${#TEMP_FILES[@]}" -eq 0 ] || rm -f "${TEMP_FILES[@]}"
}
trap cleanup_temp_files EXIT
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
set_phase() {
  CURRENT_PHASE="$1"
  log "$CURRENT_PHASE"
}
normalize_license_bundle() {
  perl -0pi -e 's/[ \t]+$//mg; s/\n+\z/\n/' "$1"
}
validate_workdir() {
  workdir_guard="${WORKDIR%/}"
  [ -n "$workdir_guard" ] || die "unsafe WORKDIR for this build script: $WORKDIR"
  case "$workdir_guard" in
    /*) ;;
    *) workdir_guard="$PWD/$workdir_guard" ;;
  esac
  case "/$workdir_guard/" in
    *"/../"*|*"/./"*)
      die "unsafe WORKDIR contains '.' or '..' path segments: $WORKDIR"
      ;;
  esac
  case "$workdir_guard" in
    "/"|"/tmp"|"/private/tmp"|"$HOME"|"$REPO_ROOT"|"$REPO_ROOT"/*)
      if [ "$DEV_MODE" -eq 1 ] || [ "$CLEAN_DEV_CACHE" -eq 1 ]; then
        case "$workdir_guard" in
          "$DEV_CACHE"|"$DEV_CACHE"/*) ;;
          *) die "unsafe WORKDIR for this build script: $WORKDIR" ;;
        esac
      else
        die "unsafe WORKDIR for this build script: $WORKDIR"
      fi
      ;;
  esac
  if [ -e "$workdir_guard" ] && [ ! -d "$workdir_guard" ]; then
    die "unsafe WORKDIR is not a directory: $WORKDIR"
  fi
  if [ -d "$workdir_guard" ]; then
    workdir_physical="$(cd "$workdir_guard" && pwd -P)" || die "cannot resolve WORKDIR: $WORKDIR"
    case "$workdir_physical" in
      "/"|"/tmp"|"/private/tmp"|"$HOME"|"$REPO_ROOT"|"$REPO_ROOT"/*)
        if [ "$DEV_MODE" -eq 1 ] || [ "$CLEAN_DEV_CACHE" -eq 1 ]; then
          case "$workdir_physical" in
            "$DEV_CACHE"|"$DEV_CACHE"/*) ;;
            *) die "unsafe WORKDIR resolves inside a protected path: $WORKDIR -> $workdir_physical" ;;
          esac
        else
          die "unsafe WORKDIR resolves inside a protected path: $WORKDIR -> $workdir_physical"
        fi
        ;;
    esac
  fi
  WORKDIR="$workdir_guard"
}
clean_dev_cache_and_exit() {
  WORKDIR="$DEV_CACHE"
  validate_workdir
  printf '\033[1;34m==> removing Android libmpv dev cache %s\033[0m\n' "$WORKDIR"
  rm -rf "$WORKDIR"
  printf 'Removed. The next --dev-mode run will rebuild the cache from scratch.\n'
  exit 0
}
setup_logging() {
  CURRENT_PHASE="initializing workdir and log file"
  command -v tee >/dev/null 2>&1 || die "missing build tool: tee"
  validate_workdir
  if [ "$CLEAN" -eq 1 ]; then
    printf '\033[1;34m==> clean requested: removing %s\033[0m\n' "$WORKDIR"
    rm -rf "$WORKDIR"
  fi
  mkdir -p "$WORKDIR"
  LOG_FILE="$WORKDIR/build-libmpv-android.log"
  : > "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  log "logging to $LOG_FILE"
  log "host=$HOST_OS workdir=$WORKDIR stage=$STAGE patch=$PATCH clean=$CLEAN dev_mode=$DEV_MODE"
}
usage() {
  sed -n '14,23p' "$0"
  exit "${1:-0}"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --abi)
      shift
      [ "$#" -gt 0 ] || die "--abi requires a value: arm64 or armv7"
      TARGET_ABI="$1"
      ;;
    --abi=*)
      TARGET_ABI="${1#--abi=}"
      ;;
    --clean)
      CLEAN=1
      ;;
    --dev-mode|--incremental|-DevMode)
      DEV_MODE=1
      ;;
    --clean-dev-cache|-CleanDevCache)
      CLEAN_DEV_CACHE=1
      ;;
    -h|--help)
      usage 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
  shift
done
case "$TARGET_ABI" in
  arm64)
    ABI="arm64"
    PREFIX_ABI="arm64-v8a"
    NDK_CLANG="aarch64-linux-android21-clang"
    MPV_DEV_BUILD_DIR="_build-arm64"
    ;;
  armv7)
    ABI="armv7l"
    PREFIX_ABI="armeabi-v7a"
    NDK_CLANG="armv7a-linux-androideabi21-clang"
    MPV_DEV_BUILD_DIR="_build"
    ;;
  *)
    die "unknown --abi '$TARGET_ABI' (expected arm64 or armv7)"
    ;;
esac
STAGE="$HERE/android/$PREFIX_ABI"
if [ "$DEV_MODE" -eq 1 ] && [ "$WORKDIR_WAS_SET" -eq 0 ]; then
  WORKDIR="$DEV_CACHE"
fi
if [ "$CLEAN_DEV_CACHE" -eq 1 ]; then
  clean_dev_cache_and_exit
fi

require_tool() {
  command -v "$1" >/dev/null 2>&1 || die "missing build tool: $1"
}

java_available() {
  command -v javac >/dev/null 2>&1 && javac -version >/dev/null 2>&1
}

case "$(uname -s)" in
  Darwin) HOST_OS=mac ;;
  Linux) HOST_OS=linux ;;
  *) die "unsupported host '$(uname -s)' — the mpv build toolchain runs on macOS or Linux only" ;;
esac
setup_logging

# --- 1. build tools -------------------------------------------------------------------
set_phase "checking host build tools"
if [ "$HOST_OS" = "mac" ]; then
  command -v brew >/dev/null || die "Homebrew required (https://brew.sh)"
  brew_log="$(mktemp "${TMPDIR:-/tmp}/quven-libmpv-brew.XXXXXX.log")"
  TEMP_FILES+=("$brew_log")
  log "running Homebrew dependency check/install (tail is printed on failure)"
  if ! brew install meson ninja nasm pkg-config cmake automake autoconf libtool coreutils gnu-sed wget gperf 2>&1 | tee "$brew_log"; then
    log "brew install returned non-zero; last 40 lines follow"
    tail -40 "$brew_log" >&2 || true
    if ! command -v meson >/dev/null || ! command -v ninja >/dev/null || ! command -v ginstall >/dev/null || ! command -v gsed >/dev/null; then
      die "Homebrew could not install required tools. If the log mentions /usr/local/share/man/man5 or man7 permissions, fix ownership with: sudo chown -R \"$(id -un)\":admin /usr/local/share/man/man5 /usr/local/share/man/man7"
    fi
    log "brew install reported an issue, but required tools are already present"
  fi
fi
# gperf: fontconfig's meson build needs the host binary; without it the failure surfaces
# thousands of lines deep as "Subproject gperf is buildable: NO" (wrap downloads are disabled).
for t in meson ninja nasm pkg-config cmake git python3 wget make unzip perl automake autoconf file gperf; do
  require_tool "$t"
done
if [ "$HOST_OS" = "mac" ]; then
  require_tool ginstall
  require_tool gsed
else
  require_tool install
  require_tool sed
fi

# sdkmanager needs a JDK
set_phase "checking JDK for sdkmanager"
if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/javac" ]; then
  export PATH="$JAVA_HOME/bin:$PATH"
fi
if ! java_available; then
  for cand in \
    "${JAVA_HOME:-}" \
    "$([ "$HOST_OS" = "mac" ] && /usr/libexec/java_home 2>/dev/null || true)" \
    "/Applications/Android Studio.app/Contents/jbr/Contents/Home" \
    "$HOME/Library/Application Support/Google/AndroidStudio"*/jbr \
    /usr/lib/jvm/* ; do
    [ -n "$cand" ] && [ -x "$cand/bin/javac" ] && { export JAVA_HOME="$cand"; export PATH="$cand/bin:$PATH"; break; }
  done
fi
java_available || die "no working JDK found (sdkmanager needs javac) — set JAVA_HOME or install a JDK / Android Studio"
log "using javac: $(command -v javac)"
[ -n "${JAVA_HOME:-}" ] && log "JAVA_HOME=$JAVA_HOME"

# --- 2. clone the pinned media-kit toolchain ------------------------------------------
set_phase "preparing pinned media-kit checkout"
log "work dir: $WORKDIR"
mkdir -p "$WORKDIR"
SRC="$WORKDIR/libmpv-android-video-build"
if [ -d "$SRC" ] && [ ! -d "$SRC/.git" ]; then
  log "removing incomplete media-kit checkout"
  rm -rf "$SRC"
fi
if [ ! -d "$SRC/.git" ]; then
  log "cloning media-kit toolchain @ $MEDIAKIT_SHA"
  git clone "$MEDIAKIT_REPO" "$SRC"
fi
cd "$SRC"
git remote set-url origin "$MEDIAKIT_REPO"
log "fetching media-kit commit $MEDIAKIT_SHA"
git fetch --depth 1 origin "$MEDIAKIT_SHA"
log "resetting checkout to pinned commit and removing patch-created untracked files"
git checkout -q --force "$MEDIAKIT_SHA"
git reset -q --hard "$MEDIAKIT_SHA"
git clean -fdq          # remove patch-created files; keep ignored deps/sdk/prefix caches
[ "$(git rev-parse HEAD)" = "$MEDIAKIT_SHA" ] || die "media-kit checkout is not at pinned SHA $MEDIAKIT_SHA"

# --- 3. apply the Quven LGPL + libplacebo(GL) delta ----------
set_phase "applying Quven media-kit patch"
log "patch file: $PATCH"
# A CRLF-rewritten checkout (Windows tools; invisible to git status under eol=lf) breaks git apply.
grep -q "$(printf '\r')" "$PATCH" && die "patch has CRLF line endings, restore it: git checkout -- $PATCH"
git apply --check --whitespace=nowarn "$PATCH" || die "failed to validate $PATCH against media-kit @ $MEDIAKIT_SHA"
git apply --whitespace=nowarn "$PATCH" || die "failed to apply $PATCH against media-kit @ $MEDIAKIT_SHA"

cd buildscripts
log "using LGPL FFmpeg flavor: flavors/default.sh -> scripts/ffmpeg.sh"
cp flavors/default.sh scripts/ffmpeg.sh   # the LGPL ffmpeg flavor is the ffmpeg build script
if grep -q -- '--disable-iconv' scripts/ffmpeg.sh; then
  log "enabling FFmpeg iconv support in scripts/ffmpeg.sh"
  if [ "$HOST_OS" = "mac" ]; then
    gsed -i 's/--disable-iconv/--enable-iconv/g' scripts/ffmpeg.sh
  else
    sed -i 's/--disable-iconv/--enable-iconv/g' scripts/ffmpeg.sh
  fi
fi
grep -q -- '--enable-iconv' scripts/ffmpeg.sh || die "failed to enable FFmpeg iconv in scripts/ffmpeg.sh"
if grep -q -- '--disable-iconv' scripts/ffmpeg.sh; then
  die "scripts/ffmpeg.sh still disables FFmpeg iconv"
fi

# Full container + parser coverage: mirror --enable-decoders (all) with --enable-demuxers +
# --enable-parsers so every container, sidecar subtitle format and codec FFmpeg can build opens on
# device. The media-kit base uses a selective allow-list that silently drops VobSub/MicroDVD/SAMI
# sidecars, standalone .sup PGS, and the av1/vp9/vc1/opus/mlp parsers even though their decoders are
# present. Muxers/encoders stay off (no on-device recording) and protocols stay curated.
log "enabling full FFmpeg demuxer + parser coverage in scripts/ffmpeg.sh"
if [ "$HOST_OS" = "mac" ]; then
  gsed -i -e 's/--disable-demuxers/--enable-demuxers/g' -e 's/--disable-parsers/--enable-parsers/g' scripts/ffmpeg.sh
else
  sed -i -e 's/--disable-demuxers/--enable-demuxers/g' -e 's/--disable-parsers/--enable-parsers/g' scripts/ffmpeg.sh
fi
grep -q -- '--enable-demuxers' scripts/ffmpeg.sh || die "failed to enable the full FFmpeg demuxer set in scripts/ffmpeg.sh"
grep -q -- '--enable-parsers' scripts/ffmpeg.sh || die "failed to enable the full FFmpeg parser set in scripts/ffmpeg.sh"
if grep -qE -- '--disable-(demuxers|parsers)' scripts/ffmpeg.sh; then
  die "scripts/ffmpeg.sh still disables the demuxer/parser set"
fi

# --- Vulkan + Dolby Vision build wiring (FIRST CUT — expect Mac build-loop iteration) ------------------
# Add two deps to the media-kit graph so libplacebo renders through Vulkan and maps Dolby Vision:
#   shaderc -> the runtime GLSL->SPIR-V compiler libplacebo's Vulkan path needs (built from google/shaderc)
#   libdovi -> Dolby Vision RPU mapping (dovi_tool's dolby_vision crate via cargo-c; pkg-config name "dovi")
# depinfo is APPENDED so the later assignments override the media-kit/patch defaults on source; the two dep
# build scripts install into the shared prefix that libplacebo's crossfile pkg-config searches. The clones
# happen after download.sh. Known Mac-loop unknowns: the NDK cmake toolchain path, cargo-c/cargo-ndk linker
# env, shaderc.pc vs shaderc_combined.pc resolution, and whether libplacebo needs an explicit
# -Dc_args=-I<Vulkan-Headers> (only the submodule init is done here).
log "wiring Vulkan + Dolby Vision (libplacebo=$LIBPLACEBO_TAG shaderc=$SHADERC_TAG libdovi=$LIBDOVI_TAG)"
if [ "$HOST_OS" = "mac" ]; then SEDBIN=gsed; else SEDBIN=sed; fi

cat >> include/depinfo.sh <<DEPINFO

# Quven pins and additions (later assignments override the earlier defaults on source).
v_ndk=$V_NDK
v_ffmpeg=$V_FFMPEG
v_harfbuzz=$V_HARFBUZZ
v_libass=$V_LIBASS
v_freetype=$V_FREETYPE
v_fribidi=$V_FRIBIDI
v_expat=$V_EXPAT
v_fontconfig=$V_FONTCONFIG
v_dav1d=$V_DAV1D
v_libxml2=$V_LIBXML2
v_libiconv=$V_LIBICONV
v_mbedtls=$V_MBEDTLS
v_libplacebo=$LIBPLACEBO_TAG
v_shaderc=$SHADERC_TAG
v_libdovi=$LIBDOVI_TAG
v_mpv=$QUVEN_MPV_REF
dep_shaderc=()
dep_libdovi=()
dep_libplacebo=(shaderc libdovi)
DEPINFO

# mpv comes from the Quven fork: retarget the hardcoded clone URL and any existing checkout.
# The fork already carries the JNI + aaudio commits, so the media-kit mpv patch files must not
# be re-applied on top (git apply would fail on the already-present changes).
log "pointing mpv at $QUVEN_MPV_REPO @ $QUVEN_MPV_REF"
"$SEDBIN" -i "s|https://github.com/mpv-player/mpv.git|$QUVEN_MPV_REPO|" include/download-deps.sh
grep -q "$QUVEN_MPV_REPO" include/download-deps.sh || die "failed to retarget the mpv clone URL in include/download-deps.sh"
# Remove the whole dir, not just the files: patch.sh globs patches/mpv/* without nullglob, so an
# empty directory would leave the literal glob and fail git apply.
rm -rf patches/mpv

# mbedtls: the libraries and headers alone. The harness's `make install` also builds the test programs,
# whose certificates need jinja2 on the host.
# Its TLS 1.3, on by default, keeps keys in a store shared by every connection, which needs threading support.
cat > scripts/mbedtls.sh <<'MBEDTLS'
#!/bin/bash -e
. ../../include/depinfo.sh
. ../../include/path.sh
case "$1" in
	build) ;;
	clean) make clean; exit 0 ;;
	*) exit 255 ;;
esac
make clean
python3 scripts/config.py set MBEDTLS_THREADING_C
python3 scripts/config.py set MBEDTLS_THREADING_PTHREAD
make CFLAGS=-fPIC -j$cores lib
mkdir -p "$prefix_dir/include" "$prefix_dir/lib"
cp -R include/mbedtls include/psa "$prefix_dir/include/"
cp library/libmbedtls.a library/libmbedx509.a library/libmbedcrypto.a "$prefix_dir/lib/"
MBEDTLS

# libxml2: its autogen runs ./configure for the host and, from 2.15, fails the step; the harness configures next.
"$SEDBIN" -i 's#|| ./autogen.sh$#|| NOCONFIGURE=1 ./autogen.sh#' scripts/libxml2.sh
grep -q 'NOCONFIGURE=1 ./autogen.sh' scripts/libxml2.sh || die "failed to stop libxml2's autogen from configuring"

# shaderc: NDK cmake cross-compile -> static libshaderc_combined + shaderc.pc in the prefix.
cat > scripts/shaderc.sh <<'SHADERC'
#!/bin/bash -e
. ../../include/depinfo.sh
. ../../include/path.sh
build=_build$ndk_suffix
case "$1" in
	build) ;;
	clean) rm -rf "$build"; exit 0 ;;
	*) exit 255 ;;
esac
ndk="$ANDROID_HOME/ndk/$v_ndk"
toolchain_file="$ndk/build/cmake/android.toolchain.cmake"
[ -f "$toolchain_file" ] || { echo "shaderc: NDK cmake toolchain missing: $toolchain_file" >&2; exit 1; }
cmake -S . -B "$build" -G Ninja \
	-DCMAKE_TOOLCHAIN_FILE="$toolchain_file" \
	-DANDROID_ABI="$(basename "$prefix_dir")" -DANDROID_PLATFORM=android-21 \
	-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/ \
	-DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON
ninja -C "$build"
DESTDIR="$prefix_dir" ninja -C "$build" install
# libplacebo resolves dependency('shaderc'); on Android link the self-contained static lib.
pc="$prefix_dir/lib/pkgconfig"
[ -f "$pc/shaderc_combined.pc" ] && cp "$pc/shaderc_combined.pc" "$pc/shaderc.pc"
SHADERC

# libdovi: cargo-c static build of dovi_tool's dolby_vision crate -> libdovi.a + dovi.pc in the prefix.
cat > scripts/libdovi.sh <<'LIBDOVI'
#!/bin/bash -e
. ../../include/depinfo.sh
. ../../include/path.sh
case "$1" in
	build) ;;
	clean) rm -rf target; exit 0 ;;
	*) exit 255 ;;
esac
command -v cargo >/dev/null || { echo "libdovi: cargo (Rust) not found" >&2; exit 1; }
command -v cargo-cinstall >/dev/null || { echo "libdovi: cargo-c not installed (cargo install cargo-c)" >&2; exit 1; }
case "$ndk_triple" in
	aarch64-linux-android) rust_target=aarch64-linux-android ;;
	arm-linux-androideabi) rust_target=armv7-linux-androideabi ;;
	*) echo "libdovi: unsupported ndk_triple '$ndk_triple'" >&2; exit 1 ;;
esac
command -v rustup >/dev/null && rustup target add "$rust_target" >/dev/null 2>&1 || true
rust_env="$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')"
rust_lc="$(printf '%s' "$rust_target" | tr '-' '_')"
export "CARGO_TARGET_${rust_env}_LINKER=$CC"
export "CC_${rust_lc}=$CC"
export "AR_${rust_lc}=llvm-ar"
cargo cinstall --release --target "$rust_target" \
	--library-type staticlib \
	--prefix / --destdir "$prefix_dir" \
	--libdir lib --includedir include --pkgconfigdir lib/pkgconfig \
	--manifest-path dolby_vision/Cargo.toml
LIBDOVI

# libplacebo: enable Vulkan + the SPIR-V compiler + Dolby Vision (keep OpenGL for the GL fallback).
# vk-proc-addr MUST be forced on: mpv passes no get_proc_addr to pl_vk_inst_create, so libplacebo has
# to link vkGetInstanceProcAddr directly or the Vulkan instance fails at runtime (androidvk black video,
# audio-only). Forcing the feature makes a missing vulkan loader a loud meson error instead.
"$SEDBIN" -i 's/-Dvulkan=disabled/-Dvulkan=enabled -Dvk-proc-addr=enabled -Dshaderc=enabled -Ddovi=enabled -Dlibdovi=enabled/' scripts/libplacebo.sh
grep -q -- '-Dvulkan=enabled' scripts/libplacebo.sh || die "failed to enable Vulkan in scripts/libplacebo.sh"
grep -q -- '-Dvk-proc-addr=enabled' scripts/libplacebo.sh || die "failed to enable vk-proc-addr in scripts/libplacebo.sh"
# mpv: enable the vulkan output (compiles the androidvk gpu-context).
"$SEDBIN" -i 's/-Dvulkan=disabled/-Dvulkan=enabled/' scripts/mpv.sh
grep -q -- '-Dvulkan=enabled' scripts/mpv.sh || die "failed to enable Vulkan in scripts/mpv.sh"

# mpv's meson dependency('vulkan', '>= 1.4.309') has no NDK-provided vulkan.pc, and the NDK sysroot
# Vulkan headers predate 1.3. Stage libplacebo's Vulkan-Headers (a modern 1.3+ copy) plus the NDK
# loader into the Android prefix and synthesize a vulkan.pc, sourced from scripts/libplacebo.sh AND
# scripts/mpv.sh right after each loads path.sh (so $DIR / $prefix_dir / $v_ndk are set) and before
# their meson configure. libplacebo needs it too: dependency('vulkan') gates its vk-proc-addr link.
cat > scripts/quven-vulkan-provision.sh <<'PROVISION'
_vkh="$DIR/deps/libplacebo/3rdparty/Vulkan-Headers/include"
_vklib=$(echo "$DIR/sdk/android-sdk-$os/ndk/$v_ndk/toolchains/llvm/prebuilt/"*/sysroot/usr/lib/$ndk_triple/26/libvulkan.so)
_vkver=$(sed -n 's/.*VK_HEADER_VERSION \([0-9][0-9]*\).*/\1/p' "$_vkh/vulkan/vulkan_core.h" | head -1)
_vkminor=$(sed -n 's/.*VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION(0, *1, *\([0-9][0-9]*\),.*/\1/p' "$_vkh/vulkan/vulkan_core.h" | head -1)
[ -d "$_vkh/vulkan" ] || { echo "vulkan provision: missing Vulkan-Headers at $_vkh" >&2; exit 1; }
[ -n "$_vkver" ] && [ -n "$_vkminor" ] || { echo "vulkan provision: no header version in $_vkh" >&2; exit 1; }
[ -f "$_vklib" ] || { echo "vulkan provision: missing NDK libvulkan.so at $_vklib" >&2; exit 1; }
mkdir -p "$prefix_dir/include" "$prefix_dir/lib/pkgconfig"
cp -R "$_vkh/vulkan" "$_vkh/vk_video" "$prefix_dir/include/"
cp "$_vklib" "$prefix_dir/lib/libvulkan.so"
cat > "$prefix_dir/lib/pkgconfig/vulkan.pc" <<VKPC
Name: vulkan
Description: Vulkan-Loader (Android NDK) with Vulkan-Headers
Version: 1.$_vkminor.$_vkver
Libs: -L/lib -lvulkan
Cflags: -I/include
VKPC
PROVISION
if ! grep -q "quven-vulkan-provision.sh" scripts/mpv.sh; then
  "$SEDBIN" -i '/include\/path.sh/a . ../../scripts/quven-vulkan-provision.sh' scripts/mpv.sh
fi
grep -q "quven-vulkan-provision.sh" scripts/mpv.sh || die "failed to wire vulkan.pc provisioning into scripts/mpv.sh"
if ! grep -q "quven-vulkan-provision.sh" scripts/libplacebo.sh; then
  "$SEDBIN" -i '/include\/path.sh/a . ../../scripts/quven-vulkan-provision.sh' scripts/libplacebo.sh
fi
grep -q "quven-vulkan-provision.sh" scripts/libplacebo.sh || die "failed to wire vulkan.pc provisioning into scripts/libplacebo.sh"

chmod +x scripts/*.sh flavors/*.sh

normalize_android_meson_prefixes() {
  log "normalizing Meson install prefixes for Android DESTDIR staging"
  python3 - <<'PY'
from pathlib import Path

scripts = [
    "scripts/dav1d.sh",
    "scripts/fftools_ffi.sh",
    "scripts/freetype.sh",
    "scripts/fribidi.sh",
    "scripts/harfbuzz.sh",
    "scripts/libogg.sh",
    "scripts/libvorbis.sh",
    "scripts/libvpx.sh",
    "scripts/mpv.sh",
]

for script in scripts:
    path = Path(script)
    text = path.read_text()
    if "--prefix" in text:
        continue
    marker = "meson setup $build "
    if marker not in text:
        raise SystemExit(f"missing Meson setup in {script}")
    text = text.replace(marker, marker + "--prefix / ", 1)
    path.write_text(text)
PY
}

normalize_android_meson_prefixes

enable_android_mpv_incremental_script() {
  [ "$DEV_MODE" -eq 1 ] || return 0
  log "enabling Meson reconfigure support in scripts/mpv.sh for dev-mode mpv rebuilds"
  python3 - scripts/mpv.sh <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
if "meson_options=(" in text and "meson setup --reconfigure" in text:
    raise SystemExit(0)

start_marker = "unset CC CXX # meson wants these unset\n"
start = text.find(start_marker)
if start < 0:
    raise SystemExit("missing unset CC/CXX marker in scripts/mpv.sh")

ninja_marker = "\nninja -C $build -j$cores\n"
end = text.find(ninja_marker, start)
if end < 0:
    raise SystemExit("missing ninja invocation in scripts/mpv.sh")
end += len(ninja_marker)

block = text[start:end]
meson_prefix = "meson setup $build "
meson_start = block.find(meson_prefix)
meson_end = block.find("\n\nninja", meson_start)
if meson_start < 0 or meson_end < 0:
    raise SystemExit("missing meson setup block in scripts/mpv.sh")

option_text = block[meson_start + len(meson_prefix):meson_end]
option_lines = []
for line in option_text.splitlines():
    cleaned = line.rstrip()
    if cleaned.endswith("\\"):
        cleaned = cleaned[:-1].rstrip()
    if cleaned:
        option_lines.append(cleaned)

if not option_lines:
    raise SystemExit("empty meson option block in scripts/mpv.sh")

array_body = "\n".join(f"\t{line}" for line in option_lines)
replacement = f"""unset CC CXX # meson wants these unset

meson_options=(
{array_body}
)

if [ -f "$build/build.ninja" ]; then
\tmeson setup --reconfigure "$build" "${{meson_options[@]}}"
else
\tmeson setup "$build" "${{meson_options[@]}}"
fi

ninja -C $build -j$cores
"""

path.write_text(text[:start] + replacement + text[end:])
PY
}

enable_android_mpv_incremental_script

remove_incomplete_git_dep() {
  dep="$1"
  if [ -d "deps/$dep" ] && [ ! -d "deps/$dep/.git" ]; then
    log "removing incomplete cached source deps/$dep"
    rm -rf "deps/$dep"
  fi
}

repair_archive_dep() {
  dep="$1"
  archive="$2"

  if [ -d "deps/$dep" ] && [ ! -f "deps/$dep/configure" ]; then
    log "removing incomplete cached source deps/$dep"
    rm -rf "deps/$dep"
  fi
  if [ ! -d "deps/$dep" ]; then
    rm -f "deps/$archive" "deps/$archive".*
  fi
}

# A cached dependency already sitting on its pin needs no network: the fetch cost 15-25s per
# dependency against servers that answer slowly, thirteen times per run, to change nothing.
# The comparison is against the LOCAL ref, so a moving one (libvpx tracks the branch meson-*) stays
# where the cache left it instead of following upstream. That is the pin behaving like a pin, but it
# is a change: QUVEN_LIBMPV_FORCE_FETCH=1 restores the unconditional fetch.
pin_existing_git_dep() {
  dep="$1"
  ref="$2"
  [ -d "deps/$dep/.git" ] || return 0
  if [ "${QUVEN_LIBMPV_FORCE_FETCH:-0}" != "1" ]; then
    head_sha="$(git -C "deps/$dep" rev-parse --verify --quiet HEAD || true)"
    want_sha="$(git -C "deps/$dep" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null || true)"
    if [ -n "$head_sha" ] && [ "$head_sha" = "$want_sha" ] && \
       [ -z "$(git -C "deps/$dep" status --porcelain)" ]; then
      log "cached source deps/$dep is already at $ref"
      return 0
    fi
  fi
  log "checking cached source deps/$dep @ $ref"
  git -C "deps/$dep" fetch --depth 1 origin "$ref"
  git -C "deps/$dep" reset -q --hard FETCH_HEAD
  git -C "deps/$dep" clean -fdq
}

repair_download_cache() {
  log "repairing cached SDK/source downloads for host=$HOST_OS"
  # shellcheck disable=SC1091
  . ./include/depinfo.sh
  cores="${cores:-}"
  ndk_triple="${ndk_triple:-}"
  # shellcheck disable=SC1091
  . ./include/path.sh

  if [ -d "sdk/android-sdk-$os" ]; then
    if [ ! -x "sdk/android-sdk-$os/cmdline-tools/latest/bin/sdkmanager" ] &&
       [ ! -x "sdk/android-sdk-$os/cmdline-tools/bin/sdkmanager" ]; then
      log "removing incomplete Android SDK command-line tools cache"
      rm -rf "sdk/android-sdk-$os"
    fi
  fi
  if [ ! -d "sdk/android-sdk-$os" ]; then
    rm -f "sdk/commandlinetools-$os-$v_sdk.zip"
    rm -f "sdk/commandlinetools-$os-$v_sdk.zip".*
  fi
  ndk_dir="sdk/android-sdk-$os/ndk/$v_ndk"
  if [ -d "$ndk_dir" ]; then
    ndk_clang_found=0
    for clang in "$ndk_dir"/toolchains/llvm/prebuilt/*/bin/"$NDK_CLANG"; do
      [ -x "$clang" ] && ndk_clang_found=1
    done
    if [ "$ndk_clang_found" -eq 0 ]; then
      log "removing incomplete Android NDK cache (missing $NDK_CLANG)"
      rm -rf "$ndk_dir"
    fi
  fi

  for dep in mbedtls dav1d libxml2 libvpx ffmpeg freetype fribidi expat fontconfig harfbuzz libass libplacebo mpv; do
    remove_incomplete_git_dep "$dep"
  done
  repair_archive_dep libogg "libogg-$v_libogg.tar.gz"
  repair_archive_dep libvorbis "libvorbis-$v_libvorbis.tar.gz"
  repair_archive_dep libiconv "libiconv-$v_libiconv.tar.gz"
  if [ -z "${ENCODERS_GPL+x}" ]; then
    for dep in libx264 fftools_ffi; do
      if [ -d "deps/$dep" ]; then
        log "removing GPL-only cached source deps/$dep"
        rm -rf "deps/$dep"
      fi
    done
  fi
  for dep in media-kit-android-helper media_kit; do
    if [ -d "deps/$dep" ]; then
      log "removing unused cached source deps/$dep"
      rm -rf "deps/$dep"
    fi
  done

  if [ -d "deps/mpv/.git" ]; then
    git -C deps/mpv remote set-url origin "$QUVEN_MPV_REPO"
  fi

  pin_existing_git_dep mbedtls "v$v_mbedtls"
  pin_existing_git_dep dav1d "$v_dav1d"
  pin_existing_git_dep libxml2 "v$v_libxml2"
  pin_existing_git_dep libvpx "meson-$v_libvpx"
  pin_existing_git_dep ffmpeg "n$v_ffmpeg"
  pin_existing_git_dep freetype "VER-$v_freetype"
  pin_existing_git_dep fribidi "v$v_fribidi"
  pin_existing_git_dep expat "$v_expat"
  pin_existing_git_dep fontconfig "$v_fontconfig"
  pin_existing_git_dep harfbuzz "$v_harfbuzz"
  pin_existing_git_dep libass "$v_libass"
  pin_existing_git_dep libplacebo "$v_libplacebo"
  if [ "$DEV_MODE" -eq 1 ] && [ -f "prefix/$PREFIX_ABI/lib/libavcodec.a" ]; then
    log "preserving deps/mpv build directory for dev-mode incremental rebuild"
  else
    pin_existing_git_dep mpv "$v_mpv"
  fi

  for dep in libxml2 mbedtls; do
    if [ -d "deps/$dep/.git" ]; then
      git -C "deps/$dep" submodule update --init --recursive
    fi
  done
  if [ -d "deps/libplacebo/.git" ]; then
    git -C deps/libplacebo submodule update --init 3rdparty/glad 3rdparty/fast_float 3rdparty/jinja 3rdparty/markupsafe 3rdparty/Vulkan-Headers
  fi
}

find_ndk_tool() {
  tool_name="$1"
  sdk_os="${os:-$HOST_OS}"
  for tool_path in "sdk/android-sdk-$sdk_os"/ndk/*/toolchains/llvm/prebuilt/*/bin/"$tool_name"; do
    [ -x "$tool_path" ] && { printf '%s\n' "$PWD/$tool_path"; return 0; }
  done
  return 1
}

verify_artifact() {
  so="$1"
  set_phase "verifying built libmpv artifact"
  [ -f "$so" ] || die "build did not produce $so (build.sh swallows sub-errors — check the log above)"

  file_out="$(file "$so")"
  log "file output: $file_out"
  case "$PREFIX_ABI:$file_out" in
    "arm64-v8a:"*"ELF 64-bit LSB shared object"*"ARM aarch64"*"dynamically linked"*"stripped"*) ;;
    "armeabi-v7a:"*"ELF 32-bit LSB shared object"*"ARM, EABI5"*"dynamically linked"*"stripped"*) ;;
    *) die "unexpected libmpv.so file type for $PREFIX_ABI: $file_out" ;;
  esac

  strings_tool="$(find_ndk_tool llvm-strings || true)"
  [ -n "$strings_tool" ] || die "could not find NDK llvm-strings to verify $so"
  log "checking embedded versions and LGPL markers with $strings_tool"
  strings_file="$(mktemp "${TMPDIR:-/tmp}/quven-libmpv-strings.XXXXXX")"
  TEMP_FILES+=("$strings_file")
  "$strings_tool" "$so" >"$strings_file"
  grep -Eq "mpv v?${V_MPV//./\\.}" "$strings_file" || die "libmpv.so does not embed mpv $V_MPV"
  grep -qF "FFmpeg version n$V_FFMPEG" "$strings_file" || die "libmpv.so does not embed FFmpeg n$V_FFMPEG"
  grep -q -- '--disable-gpl' "$strings_file" || die "FFmpeg configure string is missing --disable-gpl"
  grep -q -- '--disable-nonfree' "$strings_file" || die "FFmpeg configure string is missing --disable-nonfree"
  grep -q -- '--enable-version3' "$strings_file" || die "FFmpeg configure string is missing --enable-version3"
  grep -q -- '--enable-iconv' "$strings_file" || die "FFmpeg configure string is missing --enable-iconv"
  grep -q -- '--enable-mediacodec' "$strings_file" || die "FFmpeg configure string is missing --enable-mediacodec"
  grep -q -- '--enable-hwaccels' "$strings_file" || die "FFmpeg configure string is missing --enable-hwaccels"
  grep -q -- '--enable-decoders' "$strings_file" || die "FFmpeg configure string is missing --enable-decoders"
  grep -q -- '--enable-demuxers' "$strings_file" || die "FFmpeg configure string is missing --enable-demuxers (full container coverage)"
  grep -q -- '--enable-parsers' "$strings_file" || die "FFmpeg configure string is missing --enable-parsers (full parser coverage)"
  grep -q -- '--enable-demuxer=mpegts' "$strings_file" || die "FFmpeg configure string is missing --enable-demuxer=mpegts"
  grep -q -- '--enable-demuxer=mpegps' "$strings_file" || die "FFmpeg configure string is missing --enable-demuxer=mpegps"
  grep -q -- '--enable-filter=dynaudnorm' "$strings_file" || die "FFmpeg configure string is missing --enable-filter=dynaudnorm"
  if grep -q -- '--disable-iconv' "$strings_file"; then
    die "FFmpeg configure string still disables iconv"
  fi
  if grep -q -- '--disable-decoders' "$strings_file"; then
    die "FFmpeg configure string still disables decoders; expected the full LGPL decoder set"
  fi
  if grep -Eq -- '--enable-gpl|--enable-nonfree|libx264|libx265' "$strings_file"; then
    die "libmpv.so contains GPL/nonfree FFmpeg markers or x264/x265"
  fi
  grep -qi 'fontconfig' "$strings_file" || die "libmpv.so does not contain fontconfig markers"
  grep -q '/system/fonts' "$strings_file" || die "fontconfig fallback does not point at /system/fonts"
  grep -q 'sans-serif' "$strings_file" || die "fontconfig fallback does not contain generic family aliases"
  for hwdec_marker in \
    mediacodec \
    aimagereader \
    AImageReader \
    AHardwareBuffer; do
    grep -q "$hwdec_marker" "$strings_file" || die "libmpv.so is missing Android HW decode marker $hwdec_marker"
  done
  for component_marker in \
    mpegts \
    mpegps \
    dynaudnorm; do
    grep -qi "$component_marker" "$strings_file" || die "libmpv.so is missing FFmpeg component marker $component_marker"
  done
  for decoder_symbol in \
    ff_pgssub_decoder \
    ff_truehd_decoder \
    ff_mlp_decoder \
    ff_ccaption_decoder \
    ff_sami_decoder \
    ff_microdvd_decoder \
    ff_mpl2_decoder \
    ff_pjs_decoder \
    ff_realtext_decoder \
    ff_jacosub_decoder \
    ff_amrnb_decoder \
    ff_amrwb_decoder \
    ff_prores_decoder \
    ff_dnxhd_decoder \
    ff_ffv1_decoder \
    ff_dvvideo_decoder \
    ff_huffyuv_decoder \
    ff_utvideo_decoder \
    ff_magicyuv_decoder \
    ff_cfhd_decoder \
    ff_vvc_decoder; do
    grep -q "$decoder_symbol" "$strings_file" || die "libmpv.so is missing FFmpeg decoder symbol $decoder_symbol"
  done

  nm_tool="$(find_ndk_tool llvm-nm || true)"
  [ -n "$nm_tool" ] || die "could not find NDK llvm-nm to verify exported symbols"
  log "checking exported mpv symbols with $nm_tool"
  nm_file="$(mktemp "${TMPDIR:-/tmp}/quven-libmpv-nm.XXXXXX")"
  TEMP_FILES+=("$nm_file")
  "$nm_tool" -D "$so" >"$nm_file"
  for sym in mpv_create mpv_render_context_create mpv_render_context_render mpv_lavc_set_java_vm; do
    grep -Eq "[[:space:]]$sym$" "$nm_file" || die "libmpv.so does not export $sym"
  done
  # libplacebo must link the Vulkan loader directly (vk-proc-addr); without this import the androidvk
  # gpu-context fails to create a Vulkan instance at runtime and video renders black, audio-only.
  grep -q 'vkGetInstanceProcAddr' "$nm_file" || die "libmpv.so does not import vkGetInstanceProcAddr (libplacebo built without vk-proc-addr)"

  rm -f "$strings_file" "$nm_file"
}

append_license_files() {
  dep="$1"
  license_out="${2:-$STAGE/LICENSE}"
  found=0
  log "staging license files for deps/$dep"
  for license_file in \
    "deps/$dep"/LICENSE \
    "deps/$dep"/LICENSE.* \
    "deps/$dep"/COPYING \
    "deps/$dep"/COPYING.LIB* \
    "deps/$dep"/COPYING.LGPL* \
    "deps/$dep"/COPYING.LESSER* \
    "deps/$dep"/COPYRIGHT* \
    "deps/$dep"/Copyright* \
    "deps/$dep"/NOTICE*; do
    [ -f "$license_file" ] || continue
    case "$dep:$(basename "$license_file")" in
      libiconv:COPYING)
        continue
        ;;
    esac
    case "$(basename "$license_file")" in
      *GPL*)
        case "$(basename "$license_file")" in
          *LGPL*) ;;
          *) continue ;;
        esac
        ;;
    esac
    found=1
    {
      printf '===== %s =====\n' "$license_file"
      cat "$license_file"
      printf '\n'
    } >> "$license_out"
  done
  [ "$found" -eq 1 ]
}

diagnose_build_failure() {
  libdir="prefix/$PREFIX_ABI/lib"
  printf '\n\033[1;31m  BUILD FAILED — expected artifact is missing: %s\033[0m\n' "$SO" >&2
  if [ -d "$libdir" ]; then
    printf '  dependency artifact status in %s:\n' "$libdir" >&2
    for item in \
      "mpv:libmpv.so" \
      "ffmpeg:libavcodec.a" \
      "libplacebo:libplacebo.a" \
      "libiconv:libiconv.a" \
      "libass:libass.a" \
      "fontconfig:libfontconfig.a" \
      "expat:libexpat.a" \
      "mbedtls:libmbedtls.a" \
      "dav1d:libdav1d.a" \
      "libxml2:libxml2.a" \
      "freetype:libfreetype.a" \
      "fribidi:libfribidi.a" \
      "harfbuzz:libharfbuzz.a"; do
      dep="${item%%:*}"
      want="${item#*:}"
      if [ -e "$libdir/$want" ]; then
        printf '    \033[0;32m   built   %s\033[0m\n' "$dep" >&2
      else
        printf '    \033[1;31m   missing %s  (no %s)\033[0m\n' "$dep" "$want" >&2
      fi
    done
  else
    printf '  dependency artifact directory is missing: %s\n' "$libdir" >&2
  fi
  printf '\n  recent real error(s) in the full log:\n' >&2
  grep -nE 'FAILED:|fatal error:|error:|configure: error|ERROR:|not found using|were not met|Unknown option|ninja: build stopped|Undefined symbols|clang: error|ld: |No such file|Permission denied' "$LOG_FILE" 2>/dev/null \
    | grep -ivE 'warning:|found: (YES|NO)|has_function' | tail -12 | sed 's/^/      /' >&2 || true
}

android_dependency_artifacts_ready() {
  libdir="prefix/$PREFIX_ABI/lib"
  for artifact in \
    "$libdir/libavcodec.a" \
    "$libdir/libavformat.a" \
    "$libdir/libavutil.a" \
    "$libdir/libavfilter.a" \
    "$libdir/libswresample.a" \
    "$libdir/libswscale.a" \
    "$libdir/libass.a" \
    "$libdir/libfontconfig.a" \
    "$libdir/libexpat.a" \
    "$libdir/libiconv.a" \
    "$libdir/libplacebo.a" \
    "$libdir/libdav1d.a" \
    "$libdir/libfreetype.a" \
    "$libdir/libfribidi.a" \
    "$libdir/libharfbuzz.a" \
    "$libdir/libmbedtls.a" \
    "$libdir/libxml2.a" \
    "$libdir/pkgconfig/libass.pc" \
    "$libdir/pkgconfig/libplacebo.pc"; do
    [ -f "$artifact" ] || return 1
  done
}

prepare_dev_mpv_checkout() {
  # shellcheck disable=SC1091
  . ./include/depinfo.sh
  [ -d deps/mpv/.git ] || die "dev mode expected an existing deps/mpv git checkout after download.sh"
  log "resetting deps/mpv to pinned mpv $v_mpv while preserving $MPV_DEV_BUILD_DIR"
  git -C deps/mpv fetch --depth 1 origin "$v_mpv"
  git -C deps/mpv reset -q --hard FETCH_HEAD
  git -C deps/mpv clean -fdx -e _build-arm64 -e _build
}

apply_dev_mpv_patches() {
  patch_dir="$PWD/patches/mpv"
  # The JNI + aaudio patches are absorbed into the Quven fork as commits, so the media-kit
  # patch directory is removed after retargeting and there is nothing left to apply.
  if [ ! -d "$patch_dir" ]; then
    log "no mpv patch directory (patches absorbed into the fork); skipping"
    return 0
  fi
  log "applying mpv-only patches for dev-mode incremental rebuild"
  for patch in "$patch_dir"/*; do
    [ -f "$patch" ] || continue
    log "applying $(basename "$patch")"
    git -C deps/mpv apply "$patch"
  done
}

# --- 4. download SDK/NDK + sources, apply the mpv source patches ----------------------
export TRAVIS=1            # skip download-sdk.sh's own (sudo) brew step — tools handled above
unset ENCODERS_GPL         # force the LGPL dependency graph even if the caller exported it
set_phase "repairing cache before download"
repair_download_cache
set_phase "running download.sh (Android SDK/NDK + source deps)"
log "first run pulls ~GB; output is mirrored to $LOG_FILE"
./download.sh
set_phase "fetching Vulkan + Dolby Vision sources (shaderc, libdovi)"
# download-deps.sh unconditionally seeds a non-repo deps/shaderc placeholder (a README pointing at the
# NDK copy); replace any non-repo directory so git clone does not fail on the pre-existing path.
if [ ! -d deps/shaderc/.git ]; then
  [ -e deps/shaderc ] && rm -rf deps/shaderc
  log "cloning google/shaderc @ $SHADERC_TAG"
  git clone --depth 1 --branch "$SHADERC_TAG" https://github.com/google/shaderc.git deps/shaderc
fi
log "syncing shaderc third-party deps (glslang, SPIRV-Tools, SPIRV-Headers)"
( cd deps/shaderc && python3 ./utils/git-sync-deps )
if [ ! -d deps/libdovi/.git ]; then
  [ -e deps/libdovi ] && rm -rf deps/libdovi
  log "cloning quietvoid/dovi_tool @ $LIBDOVI_TAG"
  git clone --depth 1 --branch "$LIBDOVI_TAG" https://github.com/quietvoid/dovi_tool.git deps/libdovi
fi
set_phase "repairing cache after download"
repair_download_cache
set_phase "checking downloaded Android NDK toolchain"
find_ndk_tool "$NDK_CLANG" >/dev/null \
  || die "Android NDK is missing $NDK_CLANG after download; the SDK/NDK cache is incomplete"
DEV_DEPS_READY=0
if [ "$DEV_MODE" -eq 1 ] && android_dependency_artifacts_ready; then
  DEV_DEPS_READY=1
fi
if [ "$DEV_MODE" -eq 1 ] && [ "$DEV_DEPS_READY" -eq 1 ]; then
  set_phase "resetting and patching mpv only for dev-mode incremental build"
  prepare_dev_mpv_checkout
  apply_dev_mpv_patches
else
  if [ "$DEV_MODE" -eq 1 ]; then
    log "dev cache dependency artifacts are incomplete; resetting mpv without preserving its build directory"
    # shellcheck disable=SC1091
    . ./include/depinfo.sh
    pin_existing_git_dep mpv "$v_mpv"
  fi
  set_phase "running patch.sh (mpv Android JNI + pre-34 NDK patches)"
  ./patch.sh
fi

# Quven FFmpeg delta: Dolby Vision RPU extraction on the mediacodec decoder. An FFmpeg source
# change needs a full (non --dev-mode) build: dev-mode reuses the cached libavcodec.a.
set_phase "applying the Quven FFmpeg DOVI patch"
grep -q "$(printf '\r')" "$HERE/quven-ffmpeg-dovi-mediacodec.patch" && \
  die "patch has CRLF line endings, restore it: git checkout -- $HERE/quven-ffmpeg-dovi-mediacodec.patch"
if git -C deps/ffmpeg apply --check "$HERE/quven-ffmpeg-dovi-mediacodec.patch" 2>/dev/null; then
  git -C deps/ffmpeg apply "$HERE/quven-ffmpeg-dovi-mediacodec.patch"
elif git -C deps/ffmpeg apply --check --reverse "$HERE/quven-ffmpeg-dovi-mediacodec.patch" 2>/dev/null; then
  log "FFmpeg DOVI patch already applied"
else
  die "quven-ffmpeg-dovi-mediacodec.patch does not apply to deps/ffmpeg"
fi

# --- 5. build libmpv.so ---------------------------------------------------------------
unset ENCODERS_GPL        # default flavor = LGPL (no GPL encoders)
set_phase "preparing $PREFIX_ABI prefix"
if [ "$DEV_MODE" -eq 1 ] && [ "$DEV_DEPS_READY" -eq 1 ]; then
  log "dev cache dependency artifacts found; preserving prefix/$PREFIX_ABI and rebuilding mpv only"
  # The post-build gate is artifact existence (build.sh's exit code is unreliable both ways):
  # delete the previous install so a failed mpv compile cannot re-stage a stale .so.
  # scripts/mpv.sh is bash -e, so a ninja failure aborts before its install step recreates it.
  rm -f "prefix/$PREFIX_ABI/lib/libmpv.so"
else
  rm -rf "prefix/$PREFIX_ABI"
fi
set_phase "running build.sh for $PREFIX_ABI"
if [ "$DEV_MODE" -eq 1 ] && [ "$DEV_DEPS_READY" -eq 1 ]; then
  log "building mpv only with cached dependencies; output is mirrored to $LOG_FILE"
  ./build.sh --arch "$ABI" -n mpv || log "build.sh returned non-zero; continuing to artifact verification because build.sh failure reporting is unreliable"
else
  log "building deps + mpv; this is the long, CPU-heavy step; output is mirrored to $LOG_FILE"
  ./build.sh --clean --arch "$ABI" mpv || log "build.sh returned non-zero; continuing to artifact verification because build.sh failure reporting is unreliable"
fi

SO="prefix/$PREFIX_ABI/lib/libmpv.so"

# --- 6. strip + stage where Quven expects it ------------------------------------------
set_phase "stripping built libmpv.so"
if [ ! -f "$SO" ]; then
  diagnose_build_failure
  die "build did not produce $SO (build.sh swallows sub-errors — failure summary printed above; full log: $LOG_FILE)"
fi
NDK_STRIP="$(find_ndk_tool llvm-strip || true)"
[ -n "$NDK_STRIP" ] || die "NDK llvm-strip not found under sdk/android-sdk-$HOST_OS/ndk"
log "stripping with $NDK_STRIP"
"$NDK_STRIP" --strip-all "$SO" || die "NDK llvm-strip failed for $SO"
verify_artifact "$SO"

set_phase "staging libmpv.so and license bundle"
mkdir -p "$STAGE"
SO_TMP="$STAGE/.libmpv.so.tmp.$$"
LICENSE_TMP="$STAGE/.LICENSE.tmp.$$"
TEMP_FILES+=("$SO_TMP" "$LICENSE_TMP")
cp "$SO" "$SO_TMP"
: > "$LICENSE_TMP"
# Every library linked into libmpv.so, the shader compiler and the Dolby Vision mapper included.
for dep in mpv ffmpeg libplacebo libass fontconfig expat libiconv mbedtls dav1d libxml2 freetype fribidi harfbuzz \
           shaderc shaderc/third_party/glslang shaderc/third_party/spirv-tools shaderc/third_party/spirv-headers \
           libdovi/dolby_vision; do
  append_license_files "$dep" "$LICENSE_TMP" || die "missing license files for deps/$dep"
done
normalize_license_bundle "$LICENSE_TMP"
mv "$SO_TMP" "$STAGE/libmpv.so"
mv "$LICENSE_TMP" "$STAGE/LICENSE"

log "DONE"
printf '  staged: %s (%s)\n' "$STAGE/libmpv.so" "$(du -h "$STAGE/libmpv.so" | cut -f1)"
printf '  verified: %s, stripped, mpv %s, FFmpeg n%s LGPL, iconv, full decoders, fontconfig, required mpv symbols\n' "$PREFIX_ABI" "$V_MPV" "$V_FFMPEG"
printf '  next:   commit the staged artifact, then run the Android device gate\n'
