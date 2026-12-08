#!/usr/bin/env bash
#
# ============================================================================================
#  build-libmpv-apple.sh — DYNAMIC LGPL libmpv.xcframework (mpv + FFmpeg + libplacebo) for iOS and tvOS
# ============================================================================================
#
# Builds one slice of a self-contained, dynamically-linked, LGPL-licensed libmpv and stages it into
# the Apple .xcframework every Apple head links (tools/libmpv/apple/), beside the slices already
# staged there. The Apple twin of build-libmpv-android.sh.
#
# WHAT IT PRODUCES
#   tools/libmpv/apple/libmpv.xcframework — one self-contained dynamic libmpv.framework per slice
#   (ios-arm64, ios-arm64_x86_64-simulator, tvos-arm64, tvos-arm64_x86_64-simulator), with FFmpeg's
#   full LGPL decoder set + libplacebo + libass + every dependency static-linked INSIDE the dylib
#   (like Android's single libmpv.so). VideoToolbox hardware decode, libass CoreText fonts, the native
#   Metal context, the render.h OpenGL render API, @rpath-loadable. A run replaces its own slice and
#   keeps the others as staged.
#   Plus tools/libmpv/apple/LICENSE (the LGPL text — a distribution obligation, even closed-source).
#
# HOST REQUIREMENTS
#   macOS + Xcode ONLY (the Apple SDKs / toolchain do not exist on Linux/Windows). Homebrew, plus the
#   build tools it installs (meson ninja nasm pkg-config cmake automake libtool coreutils gnu-sed), and
#   rustup with cargo-c; tvOS also needs the nightly toolchain with rust-src (its Rust targets are tier 3).
#
# USAGE
#   tools/libmpv/build-libmpv-apple.sh --platform <ios|ios-simulator|tvos|tvos-simulator>
#                                      [--clean] [--quiet-build] [--dev-mode] [--clean-dev-cache] [--help]
#     --platform          the slice to build (required); the simulator slices hold arm64 and x86_64.
#     --clean             wipe the selected work tree (WORKDIR) and rebuild every dependency from scratch.
#     --quiet-build       funnel the (very verbose) per-library compiler output to a log file and
#                         print only this script's own phase narration (default: stream everything).
#     --dev-mode          use tools/libmpv/.devcache/<platform> and rebuild only mpv when dependency artifacts exist.
#     --clean-dev-cache   remove tools/libmpv/.devcache/<platform> and exit. The cache can be several GB.
#     --help              print this configuration summary and exit.
#
# CONFIGURATION — everything below is overridable via environment variables (defaults shown):
#   Source pins (bump here to move the whole stack; the patch tracks these versions):
#     QUVEN_MPV_REPO=https://github.com/quventv/mpv.git  QUVEN_MPV_REF=<pinned commit>
#         mpv source = the Quven fork (upstream master base + the Quven interop commits), same
#         repo/pin pattern as build-libmpv-android.sh. Advance both pins together.
#     V_MPV=v0.42.0  the fork's base version: drives the framework version + the embedded
#         version-string verification only (the fork's MPV_VERSION is "0.42.0-UNKNOWN").
#     QUVEN_LIBPLACEBO_REF=<pinned commit>  V_FFMPEG=n9.1  V_HARFBUZZ=15.2.0  V_LIBASS=0.17.5
#     V_FREETYPE=VER-2-15-0  V_FRIBIDI=v1.0.18  V_LCMS=lcms2.20  V_DAV1D=1.5.5  V_UCHARDET=v0.0.8
#   Toolchain + target:
#     KAREL_SHA=<pinned>     karelrooted/libmpv commit (the build harness this delta patches)
#     MIN_OS=15.0            minimum deployment target of the slice (iOS or tvOS)
#     (architectures, SDK, harness platform and Rust targets follow --platform; see platform_profile)
#     BUILD_LIBS="..."       dependency-ordered GL-only LGPL build set
#   Output identity + locations:
#     FW_NAME=libmpv        framework name (drives the binary, install_name, modulemap, Info.plist)
#     BUNDLE_ID=tv.quven.libmpv   framework CFBundleIdentifier
#     STAGE=<tools/libmpv/apple> where the .xcframework + LICENSE are written
#     WORKDIR=$TMPDIR/quven-libmpv-apple-build/<platform>   build scratch (source + object tree), one
#             per platform so the four slices can build side by side and a rerun reuses its tree;
#             in --dev-mode the default is tools/libmpv/.devcache/<platform> and persists across runs.
#             Full command output is mirrored to $WORKDIR/build-libmpv-apple.log.
#
# WHY THIS IS NOT A ONE-LINE VERSION BUMP — the walls the patch + this script encode (each was a
# real failure on a current Xcode/iOS SDK):
#   - libplacebo became MANDATORY in mpv 0.41, and its public vulkan.h needs the Vulkan-Headers
#     submodule even with Vulkan disabled (Android's NDK ships vulkan.h; the iOS SDK does not);
#   - FFmpeg's --enable-libplacebo wants a Vulkan-built libplacebo, so FFmpeg drops libplacebo
#     (mpv links it directly); FFmpeg also drops --disable-postproc (removed in FFmpeg 8) and the
#     orphan libbluray/openssl/shaderc, using securetransport + videotoolbox instead;
#   - freetype's bundled libpng pulls a removed <fp.h> -> png disabled;
#   - harfbuzz/libass from 2023 fail on the iOS 26 SDK (e.g. sincosf) -> bumped current;
#   - libplacebo's .pc lacks -lc++ (it is C++), breaking FFmpeg's static link test;
#   - mpv drops luajit + the macOS-only coreaudio/avfoundation audio (AudioDeviceID), keeping
#     audiounit; the meson cross-file gets -isysroot so meson-GENERATED objects target iOS, not the
#     host macOS (a mismatched object aborts the final link — done here, not in the patch, so the
#     SDK path is resolved per-machine and never hardcoded).
# ============================================================================================
set -Eeuo pipefail

# Homebrew's rustup is keg-only: libdovi's cargo-c build needs it and the cargo tools on PATH.
for _rust_bin in /usr/local/opt/rustup/bin /opt/homebrew/opt/rustup/bin "$HOME/.cargo/bin"; do
  if [ -d "$_rust_bin" ]; then PATH="$_rust_bin:$PATH"; fi
done
export PATH

# ---- configuration (all overridable via env) -----------------------------------------
KAREL_REPO="${KAREL_REPO:-https://github.com/karelrooted/libmpv}"
KAREL_SHA="${KAREL_SHA:-3e370bb6763194050dca955dc3ce40465fc5aa6e}"
QUVEN_MPV_REPO="${QUVEN_MPV_REPO:-https://github.com/quventv/mpv.git}"
# quven/metal-context head: upstream with the Metal gpu-context, hwdec_vt Metal support, the vo reconfigured when
# the CAMetalLayer resizes (rotation, fullscreen), render-path diagnostics and the frame-mirror options.
QUVEN_MPV_REF="${QUVEN_MPV_REF:-bb29c88a5c5858de116307e5eee2c067cb34c8ab}"
QUVEN_LIBPLACEBO_REPO="${QUVEN_LIBPLACEBO_REPO:-https://github.com/quventv/libplacebo.git}"
# quven/metal-backend head: libplacebo past v7.387.0 with the native Metal backend, fp16 LUT fallback, swapchain
# diagnostics and the mirror-pool, command-buffer sweep and validation fixes.
QUVEN_LIBPLACEBO_REF="${QUVEN_LIBPLACEBO_REF:-fc7de37094c5f2cf8cfada8026539cbe888ed899}"
V_MPV="${V_MPV:-v0.42.0}"
V_FFMPEG="${V_FFMPEG:-n9.1}"
V_HARFBUZZ="${V_HARFBUZZ:-15.2.0}"
V_LIBASS="${V_LIBASS:-0.17.5}"
# The harness pins these to 2023 commits of its own; the tags below replace them.
V_FREETYPE="${V_FREETYPE:-VER-2-15-0}"
V_FRIBIDI="${V_FRIBIDI:-v1.0.18}"
V_LCMS="${V_LCMS:-lcms2.20}"
V_DAV1D="${V_DAV1D:-1.5.5}"
V_UCHARDET="${V_UCHARDET:-v0.0.8}"
# The libc++ of current Xcode warns below 15, and shaderc builds with warnings as errors.
MIN_OS="${MIN_OS:-15.0}"
BUILD_LIBS_EXPLICIT="${BUILD_LIBS:+1}"
BUILD_LIBS="${BUILD_LIBS:-freetype fribidi harfbuzz libass littlecms libdav1d shaderc libdovi spirv-cross libplacebo ffmpeg uchardet mpv}"
FW_NAME="${FW_NAME:-libmpv}"
BUNDLE_ID="${BUNDLE_ID:-tv.quven.libmpv}"

# Vulkan (MoltenVK) + Dolby Vision additions. mpv renders via vo=gpu-next + the karelrooted MoltenVK
# gpu-context (--wid = CAMetalLayer); shaderc = libplacebo's runtime SPIR-V compiler; libdovi = the
# Dolby Vision RPU mapper (pkg-config "dovi"). GL (render.h / videotoolbox-gl) stays enabled alongside.
MOLTENVK_TAG="${MOLTENVK_TAG:-v1.4.2}"
SHADERC_TAG="${SHADERC_TAG:-v2026.5}"
SPIRV_CROSS_TAG="${SPIRV_CROSS_TAG:-vulkan-sdk-1.4.363.0}"
LIBDOVI_TAG="${LIBDOVI_TAG:-libdovi-3.4.0}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
PATCH="${PATCH:-$HERE/karelrooted-lgpl-mpv041-apple.patch}"
STAGE="${STAGE:-$HERE/apple}"

# One row per slice: the harness platform (build.sh -p, meson/<platform>-<arch>.txt, build/scratch-<platform>),
# its architectures, SDK, deployment flag, slice identifier, Mach-O platform (vtool), bundle platform,
# CMake system, MoltenVK slice, and the Rust toolchain and targets libdovi builds with (tvOS targets are
# tier 3: nightly with -Zbuild-std).
platform_profile() {
  RUST_TOOLCHAIN=stable; RUST_BUILD_STD=
  case "$1" in
    ios)
      HARNESS_PLATFORM=ios; ARCHS="arm64"; SDK_NAME=iphoneos; MIN_FLAG=-mios-version-min
      SLICE_ID=ios-arm64; VTOOL_PLATFORM=IOS; BUNDLE_PLATFORM=iPhoneOS; CMAKE_SYSTEM=iOS
      MVK_SLICE=ios-arm64; RUST_TARGET_arm64=aarch64-apple-ios ;;
    ios-simulator)
      HARNESS_PLATFORM=isimulator; ARCHS="arm64 x86_64"; SDK_NAME=iphonesimulator; MIN_FLAG=-mios-simulator-version-min
      SLICE_ID=ios-arm64_x86_64-simulator; VTOOL_PLATFORM=IOSSIMULATOR; BUNDLE_PLATFORM=iPhoneSimulator; CMAKE_SYSTEM=iOS
      MVK_SLICE=ios-arm64_x86_64-simulator; RUST_TARGET_arm64=aarch64-apple-ios-sim; RUST_TARGET_x86_64=x86_64-apple-ios ;;
    tvos)
      HARNESS_PLATFORM=tvos; ARCHS="arm64"; SDK_NAME=appletvos; MIN_FLAG=-mtvos-version-min
      SLICE_ID=tvos-arm64; VTOOL_PLATFORM=TVOS; BUNDLE_PLATFORM=AppleTVOS; CMAKE_SYSTEM=tvOS
      MVK_SLICE=tvos-arm64_arm64e; RUST_TARGET_arm64=aarch64-apple-tvos
      RUST_TOOLCHAIN=nightly; RUST_BUILD_STD=-Zbuild-std=std,panic_abort ;;
    tvos-simulator)
      HARNESS_PLATFORM=tvsimulator; ARCHS="arm64 x86_64"; SDK_NAME=appletvsimulator; MIN_FLAG=-mtvos-simulator-version-min
      SLICE_ID=tvos-arm64_x86_64-simulator; VTOOL_PLATFORM=TVOSSIMULATOR; BUNDLE_PLATFORM=AppleTVSimulator; CMAKE_SYSTEM=tvOS
      MVK_SLICE=tvos-arm64_x86_64-simulator; RUST_TARGET_arm64=aarch64-apple-tvos-sim; RUST_TARGET_x86_64=x86_64-apple-tvos
      RUST_TOOLCHAIN=nightly; RUST_BUILD_STD=-Zbuild-std=std,panic_abort ;;
    *)
      echo "unknown --platform '$1' (ios, ios-simulator, tvos, tvos-simulator)" >&2; exit 2 ;;
  esac
}

PLATFORM_NAME_ARG=
CLEAN=0; QUIET_BUILD=0; DEV_MODE=0; CLEAN_DEV_CACHE=0
while [ "$#" -gt 0 ]; do
  arg="$1"; shift
  case "$arg" in
    --platform) [ "$#" -gt 0 ] || { echo "--platform needs a value (try --help)" >&2; exit 2; }; PLATFORM_NAME_ARG="$1"; shift ;;
    --platform=*) PLATFORM_NAME_ARG="${arg#--platform=}" ;;
    --clean) CLEAN=1 ;;
    --dev-mode|--incremental|-DevMode) DEV_MODE=1 ;;
    --clean-dev-cache|-CleanDevCache) CLEAN_DEV_CACHE=1 ;;
    --quiet-build) QUIET_BUILD=1 ;;
    -h|--help) awk 'NR>1 && /^set -.*euo pipefail/{exit} NR>1{sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 2 ;;
  esac
done
[ -n "$PLATFORM_NAME_ARG" ] || { echo "--platform is required: ios, ios-simulator, tvos or tvos-simulator (try --help)" >&2; exit 2; }
platform_profile "$PLATFORM_NAME_ARG"
DEV_CACHE="$HERE/.devcache/$PLATFORM_NAME_ARG"
WORKDIR_WAS_SET=0
if [ "${WORKDIR+x}" = x ]; then
  WORKDIR_WAS_SET=1
fi
WORKDIR="${WORKDIR:-${TMPDIR:-/tmp}/quven-libmpv-apple-build/$PLATFORM_NAME_ARG}"
if [ "$DEV_MODE" -eq 1 ] && [ "$WORKDIR_WAS_SET" -eq 0 ]; then
  WORKDIR="$DEV_CACHE"
fi

# ---- logging helpers (pervasive, phased) ---------------------------------------------
START_TS=$SECONDS
LOG_FILE=
BUILDLOG=
CURRENT_PHASE="startup"
_elapsed() { printf '%dm%02ds' $(( (SECONDS-START_TS)/60 )) $(( (SECONDS-START_TS)%60 )); }
failure_context() {
  printf '  phase: %s\n' "$CURRENT_PHASE" >&2
  printf '  cwd: %s\n' "$PWD" >&2
  printf '  workdir: %s\n' "$WORKDIR" >&2
  printf '  stage: %s\n' "$STAGE" >&2
  [ -n "${K:-}" ] && printf '  source checkout: %s\n' "$K" >&2
  [ -n "${BUILDLOG:-}" ] && printf '  compiler log: %s\n' "$BUILDLOG" >&2
  [ -n "${LOG_FILE:-}" ] && printf '  full log: %s\n' "$LOG_FILE" >&2
}
phase()  { CURRENT_PHASE="${1} ${2}"; printf '\n\033[1;34m==> [%s | %s] %s\033[0m\n' "${1}" "$(_elapsed)" "${2}"; }   # phase N/7 header
step()   { printf '    \033[0;36m-> %s\033[0m\n' "$*"; }                                    # sub-step
ok()     { printf '    \033[0;32m   OK  %s\033[0m\n' "$*"; }                                # verification pass
note()   { printf '    \033[0;90m   %s\033[0m\n' "$*"; }                                    # detail / dim
die()    { trap - ERR; printf '\n\033[1;31mERROR (%s): %s\033[0m\n' "$(_elapsed)" "$*" >&2; failure_context; exit 1; }
normalize_license_bundle() { perl -0pi -e 's/[ \t]+$//mg; s/\n+\z/\n/' "$1"; }
# Any UNANTICIPATED failure (a command tripping set -e without an explicit die) is reported with the
# exact location + command, so a surprise never leaves you guessing where it broke.
trap 'rc=$?; trap - ERR; printf "\n\033[1;31mUNEXPECTED FAILURE (rc=%s, elapsed %s)\n  at %s line %s\n  while running: %s\033[0m\n" "$rc" "$(_elapsed)" "${BASH_SOURCE[0]##*/}" "$LINENO" "$BASH_COMMAND" >&2; failure_context; exit "$rc"' ERR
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
  printf '\033[1;34m==> removing iOS libmpv dev cache %s\033[0m\n' "$WORKDIR"
  rm -rf "$WORKDIR"
  printf 'Removed. The next --dev-mode run will rebuild the cache from scratch.\n'
  exit 0
}
validate_stage() {
  stage_guard="${STAGE%/}"
  [ -n "$stage_guard" ] || die "unsafe STAGE for this build script: $STAGE"
  case "$stage_guard" in
    /*) ;;
    *) stage_guard="$PWD/$stage_guard" ;;
  esac
  case "/$stage_guard/" in
    *"/../"*|*"/./"*)
      die "unsafe STAGE contains '.' or '..' path segments: $STAGE"
      ;;
  esac
  case "$stage_guard" in
    "/"|"/tmp"|"/private/tmp"|"$HOME"|"$REPO_ROOT"|"$HERE")
      die "unsafe STAGE for this build script: $STAGE"
      ;;
  esac
  case "$stage_guard" in
    "$REPO_ROOT"/*)
      case "$stage_guard" in
        "$HERE/apple"|"$HERE/apple"/*) ;;
        *) die "unsafe STAGE inside the repo outside tools/libmpv/apple: $STAGE" ;;
      esac
      ;;
  esac
  if [ -e "$stage_guard" ] && [ ! -d "$stage_guard" ]; then
    die "unsafe STAGE is not a directory: $STAGE"
  fi
  if [ -d "$stage_guard" ]; then
    stage_physical="$(cd "$stage_guard" && pwd -P)" || die "cannot resolve STAGE: $STAGE"
    case "$stage_physical" in
      "/"|"/tmp"|"/private/tmp"|"$HOME"|"$REPO_ROOT"|"$HERE")
        die "unsafe STAGE resolves to a protected path: $STAGE -> $stage_physical"
        ;;
    esac
    case "$stage_physical" in
      "$REPO_ROOT"/*)
        case "$stage_physical" in
          "$HERE/apple"|"$HERE/apple"/*) ;;
          *) die "unsafe STAGE resolves inside the repo outside tools/libmpv/apple: $STAGE -> $stage_physical" ;;
        esac
        ;;
    esac
  fi
  STAGE="$stage_guard"
}
validate_identity() {
  case "$FW_NAME" in
    ""|*/*|*..*)
      die "unsafe FW_NAME for this build script: $FW_NAME"
      ;;
  esac
}
setup_logging() {
  CURRENT_PHASE="initializing workdir and log file"
  command -v tee >/dev/null 2>&1 || die "missing build tool: tee"
  validate_workdir
  validate_stage
  validate_identity
  if [ "$CLEAN" -eq 1 ]; then
    printf '\033[1;34m==> clean requested: removing %s\033[0m\n' "$WORKDIR"
    rm -rf "$WORKDIR"
  fi
  mkdir -p "$WORKDIR"
  LOG_FILE="$WORKDIR/build-libmpv-apple.log"
  : > "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  note "full log        : $LOG_FILE"
}
if [ "$CLEAN_DEV_CACHE" -eq 1 ]; then
  clean_dev_cache_and_exit
fi
setup_logging

phase "0/7" "configuration"
note  "target          : $PLATFORM_NAME_ARG -> slice $SLICE_ID ($ARCHS, $SDK_NAME, min $MIN_OS)"
note  "sources         : mpv fork @ $QUVEN_MPV_REF (base $V_MPV) | ffmpeg $V_FFMPEG | libplacebo fork @ $QUVEN_LIBPLACEBO_REF | harfbuzz $V_HARFBUZZ | libass $V_LIBASS"
note  "harness         : karelrooted @ ${KAREL_SHA:0:12}"
note  "build set       : $BUILD_LIBS"
note  "framework       : $FW_NAME ($BUNDLE_ID)"
note  "work dir        : $WORKDIR  (clean=$CLEAN dev_mode=$DEV_MODE)"
note  "stage to        : $STAGE"

# ---- 1. host + tools -----------------------------------------------------------------
phase "1/7" "host + build tools"
[ "$(uname -s)" = "Darwin" ] || die "Apple builds require macOS + Xcode (host is $(uname -s))"
ok "host is macOS"
command -v xcrun >/dev/null || die "Xcode command-line tools required (xcrun not found)"
SDK_PATH="$(xcrun -sdk "$SDK_NAME" --show-sdk-path 2>/dev/null)" || die "no $SDK_NAME SDK — install Xcode"
ok "Xcode SDK : $SDK_PATH"
command -v brew >/dev/null || die "Homebrew required (https://brew.sh)"
# Only a missing formula is installed: `brew install` of a present one upgrades it and its
# dependencies, which removes meson under a slice building beside this one.
MISSING_FORMULAE="$(for f in meson ninja nasm pkg-config cmake automake libtool coreutils gnu-sed wget; do
  brew list --versions "$f" >/dev/null 2>&1 || printf '%s ' "$f"; done)"
if [ -n "$MISSING_FORMULAE" ]; then
  step "installing missing build tools via Homebrew: $MISSING_FORMULAE"
  # shellcheck disable=SC2086
  brew install $MISSING_FORMULAE || \
    note "brew install reported an issue; continuing only if required tools are already present. If Homebrew reports /usr/local/share/man/man5 or man7 permissions, fix ownership with: sudo chown -R \"$(id -un)\":admin /usr/local/share/man/man5 /usr/local/share/man/man7"
else
  step "Homebrew build tools already installed"
fi
for t in meson ninja nasm pkg-config cmake git python3 ginstall gsed; do
  command -v "$t" >/dev/null || die "missing build tool: $t"
done
ok "all build tools present (meson ninja nasm pkg-config cmake git python3 ginstall gsed)"
command -v rustup >/dev/null || die "rustup required for libdovi (brew install rustup)"
command -v cargo-cinstall >/dev/null || die "cargo-c required for libdovi (cargo install cargo-c)"
if [ -n "$RUST_BUILD_STD" ]; then
  step "ensuring Rust $RUST_TOOLCHAIN with rust-src (tier-3 targets build their standard library)"
  rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal --component rust-src >/dev/null \
    || die "rustup could not install $RUST_TOOLCHAIN with rust-src"
else
  for arch in $ARCHS; do
    eval "rust_target=\${RUST_TARGET_$arch}"
    step "ensuring Rust target $rust_target"
    rustup target add --toolchain "$RUST_TOOLCHAIN" "$rust_target" >/dev/null || die "rustup could not add $rust_target"
  done
fi
ok "Rust $RUST_TOOLCHAIN ready for libdovi ($(for arch in $ARCHS; do eval "printf '%s ' \${RUST_TARGET_$arch}"; done))"

# ---- 2. clone the pinned karelrooted toolchain (idempotent) --------------------------
phase "2/7" "build harness (karelrooted/libmpv)"
mkdir -p "$WORKDIR"
K="$WORKDIR/libmpv"
if [ -d "$K" ] && [ ! -d "$K/.git" ]; then
  step "removing incomplete harness checkout at $K"
  rm -rf "$K"
fi
if [ ! -d "$K/.git" ]; then
  step "cloning $KAREL_REPO"
  git clone "$KAREL_REPO" "$K"
else
  step "reusing existing clone at $K"
fi
cd "$K"
git fetch --depth 1 origin "$KAREL_SHA" || note "fetch failed; trying the existing checkout for ${KAREL_SHA:0:12}"
git checkout -q "$KAREL_SHA"
git reset -q --hard "$KAREL_SHA"    # reset tracked harness files so the patch re-applies cleanly
git clean -fdq scripts meson        # remove patch-created untracked files if a future patch adds any
ok "harness pinned @ ${KAREL_SHA:0:12} (scripts/meson reset to pristine)"

# ---- 3. acquire source at the pinned versions (idempotent) ---------------------------
phase "3/7" "source acquisition"
acquire() {  # <vendor-path> <repo-url> <tag>
  if [ -d "$1/.git" ]; then
    step "$1 -> $3 (refresh existing checkout)"
    if git -C "$1" fetch --depth 1 origin "$3"; then
      # -f: the previous run patches sources in-tree, and a PIN BUMP moves to a different commit —
      # a plain checkout refuses to overwrite the dirty files.
      git -C "$1" checkout -qf FETCH_HEAD
      git -C "$1" reset -q --hard FETCH_HEAD
      git -C "$1" clean -fdq
      note "$1 pinned @ $3"
      return 0
    fi
    if [ "$(git -C "$1" describe --tags --exact-match 2>/dev/null || true)" = "$3" ]; then
      note "$1 fetch failed, but existing checkout is already @ $3; resetting local changes"
      git -C "$1" reset -q --hard
      git -C "$1" clean -fdq
      return 0
    fi
    note "$1 cache cannot reach $3 and is not already pinned; recloning"
    rm -rf "$1"
  elif [ -e "$1" ]; then
    step "removing incomplete $1"
    rm -rf "$1"
  fi
  step "$1 <- $3"
  git submodule deinit -f "$1" >/dev/null 2>&1 || true
  rm -rf "$1"
  git clone --depth 1 --branch "$3" "$2" "$1" || die "clone $1 @ $3 failed"
}
# mpv comes from the Quven fork at a commit pin (not a tag), so acquire() does not fit: --branch
# cannot clone a SHA and a shallow fetch cannot resolve an abbreviated one. Clone the fork whole
# once, resolve the pin locally, and fail closed if HEAD is not the pinned commit.
acquire_mpv_fork() {
  if [ -d Vendor/mpv/.git ]; then
    step "Vendor/mpv -> Quven fork @ $QUVEN_MPV_REF (refresh existing checkout)"
    git -C Vendor/mpv remote set-url origin "$QUVEN_MPV_REPO"
    git -C Vendor/mpv cat-file -e "$QUVEN_MPV_REF^{commit}" 2>/dev/null \
      || git -C Vendor/mpv fetch origin \
      || note "Vendor/mpv fetch failed; recloning if the pin is unreachable"
  fi
  if ! git -C Vendor/mpv cat-file -e "$QUVEN_MPV_REF^{commit}" 2>/dev/null; then
    step "Vendor/mpv <- $QUVEN_MPV_REPO (full clone: the pin is a commit, not a tag)"
    git submodule deinit -f Vendor/mpv >/dev/null 2>&1 || true
    rm -rf Vendor/mpv
    git clone "$QUVEN_MPV_REPO" Vendor/mpv || die "clone Vendor/mpv from $QUVEN_MPV_REPO failed"
    git -C Vendor/mpv cat-file -e "$QUVEN_MPV_REF^{commit}" 2>/dev/null \
      || die "fork pin $QUVEN_MPV_REF not found in $QUVEN_MPV_REPO"
  fi
  git -C Vendor/mpv checkout -qf --detach "$QUVEN_MPV_REF"
  git -C Vendor/mpv reset -q --hard
  if [ "$DEV_MODE" -eq 1 ]; then
    git -C Vendor/mpv clean -fdxq
  else
    git -C Vendor/mpv clean -fdq
  fi
  MPV_HEAD="$(git -C Vendor/mpv rev-parse HEAD)"
  case "$MPV_HEAD" in
    "$QUVEN_MPV_REF"*) ;;
    *) die "Vendor/mpv is at $MPV_HEAD, not the pinned fork ref $QUVEN_MPV_REF" ;;
  esac
  note "Vendor/mpv pinned @ ${MPV_HEAD:0:12} (Quven fork)"
}
# libplacebo also comes from a Quven fork at a commit pin (the native Metal backend branch).
acquire_libplacebo_fork() {
  if [ -d Vendor/libplacebo/.git ]; then
    step "Vendor/libplacebo -> Quven fork @ $QUVEN_LIBPLACEBO_REF (refresh existing checkout)"
    git -C Vendor/libplacebo remote set-url origin "$QUVEN_LIBPLACEBO_REPO"
    git -C Vendor/libplacebo cat-file -e "$QUVEN_LIBPLACEBO_REF^{commit}" 2>/dev/null \
      || git -C Vendor/libplacebo fetch origin \
      || note "Vendor/libplacebo fetch failed; recloning if the pin is unreachable"
  fi
  if ! git -C Vendor/libplacebo cat-file -e "$QUVEN_LIBPLACEBO_REF^{commit}" 2>/dev/null; then
    step "Vendor/libplacebo <- $QUVEN_LIBPLACEBO_REPO (full clone: the pin is a commit, not a tag)"
    git submodule deinit -f Vendor/libplacebo >/dev/null 2>&1 || true
    rm -rf Vendor/libplacebo
    git clone "$QUVEN_LIBPLACEBO_REPO" Vendor/libplacebo || die "clone Vendor/libplacebo from $QUVEN_LIBPLACEBO_REPO failed"
    git -C Vendor/libplacebo cat-file -e "$QUVEN_LIBPLACEBO_REF^{commit}" 2>/dev/null \
      || die "fork pin $QUVEN_LIBPLACEBO_REF not found in $QUVEN_LIBPLACEBO_REPO"
  fi
  git -C Vendor/libplacebo checkout -qf --detach "$QUVEN_LIBPLACEBO_REF"
  git -C Vendor/libplacebo reset -q --hard
  if [ "$DEV_MODE" -eq 1 ]; then
    git -C Vendor/libplacebo clean -fdxq
  else
    git -C Vendor/libplacebo clean -fdq
  fi
  LPL_HEAD="$(git -C Vendor/libplacebo rev-parse HEAD)"
  case "$LPL_HEAD" in
    "$QUVEN_LIBPLACEBO_REF"*) ;;
    *) die "Vendor/libplacebo is at $LPL_HEAD, not the pinned fork ref $QUVEN_LIBPLACEBO_REF" ;;
  esac
  note "Vendor/libplacebo pinned @ ${LPL_HEAD:0:12} (Quven fork, native Metal backend)"
}
acquire_mpv_fork
acquire_libplacebo_fork
acquire Vendor/ffmpeg     https://github.com/FFmpeg/FFmpeg.git               "$V_FFMPEG"
acquire Vendor/harfbuzz   https://github.com/harfbuzz/harfbuzz.git           "$V_HARFBUZZ"
acquire Vendor/libass     https://github.com/libass/libass.git               "$V_LIBASS"
acquire Vendor/freetype   https://github.com/freetype/freetype.git           "$V_FREETYPE"
acquire Vendor/fribidi    https://github.com/fribidi/fribidi.git             "$V_FRIBIDI"
acquire Vendor/littlecms  https://github.com/mm2/Little-CMS.git              "$V_LCMS"
acquire Vendor/libdav1d   https://code.videolan.org/videolan/dav1d.git       "$V_DAV1D"
acquire Vendor/uchardet   https://gitlab.freedesktop.org/uchardet/uchardet.git "$V_UCHARDET"
# libplacebo needs glad (GL loader) + Vulkan-Headers (its public vulkan.h, even with Vulkan off);
# NOT --recursive, which slowly fetches the otherwise-unused Vulkan-Headers tree and stalls.
step "initialising libplacebo GL submodules (glad, fast_float, jinja, markupsafe, Vulkan-Headers)"
( cd Vendor/libplacebo && git submodule update --init --depth 1 \
    3rdparty/glad 3rdparty/fast_float 3rdparty/jinja 3rdparty/markupsafe 3rdparty/Vulkan-Headers ) \
  || die "libplacebo submodule init failed"
step "acquiring Vulkan deps: shaderc $SHADERC_TAG + libdovi $LIBDOVI_TAG"
acquire Vendor/shaderc https://github.com/google/shaderc.git "$SHADERC_TAG"
step "syncing shaderc third-party deps (glslang, SPIRV-Tools, SPIRV-Headers)"
( cd Vendor/shaderc && python3 ./utils/git-sync-deps ) || die "shaderc git-sync-deps failed"
acquire Vendor/libdovi https://github.com/quietvoid/dovi_tool.git "$LIBDOVI_TAG"
step "acquiring SPIRV-Cross $SPIRV_CROSS_TAG (SPIR-V -> MSL for the Metal backend)"
acquire Vendor/spirv-cross https://github.com/KhronosGroup/SPIRV-Cross.git "$SPIRV_CROSS_TAG"
MOLTENVK_STAGE="$WORKDIR/moltenvk-$MOLTENVK_TAG"
MOLTENVK_LIB="$MOLTENVK_STAGE/static/MoltenVK.xcframework/$MVK_SLICE/libMoltenVK.a"
if [ ! -f "$MOLTENVK_LIB" ]; then
  step "fetching MoltenVK $MOLTENVK_TAG (prebuilt static xcframework, slice $MVK_SLICE)"
  rm -rf "$MOLTENVK_STAGE"; mkdir -p "$MOLTENVK_STAGE"
  curl -fsSL "https://github.com/KhronosGroup/MoltenVK/releases/download/$MOLTENVK_TAG/MoltenVK-all.tar" \
    | tar xf - -C "$MOLTENVK_STAGE" --strip-components=2 \
        "MoltenVK/MoltenVK/static/MoltenVK.xcframework/$MVK_SLICE" MoltenVK/MoltenVK/include \
    || die "MoltenVK $MOLTENVK_TAG fetch/extract failed"
fi
[ -f "$MOLTENVK_LIB" ] || die "MoltenVK libMoltenVK.a missing after fetch: $MOLTENVK_LIB"
# The licence sits above the folders extracted from the release archive.
[ -f "$MOLTENVK_STAGE/LICENSE" ] \
  || curl -fsSL -o "$MOLTENVK_STAGE/LICENSE" "https://raw.githubusercontent.com/KhronosGroup/MoltenVK/$MOLTENVK_TAG/LICENSE" \
  || die "MoltenVK $MOLTENVK_TAG licence fetch failed"
# IOKit backs MoltenVK where the SDK has it; the tvOS device SDK has none.
QUVEN_VK_FRAMEWORKS="-framework Metal -framework IOSurface -framework QuartzCore -framework Foundation -framework CoreGraphics -framework UIKit"
[ -d "$SDK_PATH/System/Library/Frameworks/IOKit.framework" ] && QUVEN_VK_FRAMEWORKS="$QUVEN_VK_FRAMEWORKS -framework IOKit"
export MOLTENVK_STAGE MOLTENVK_LIB QUVEN_VK_FRAMEWORKS
ok "source ready (mpv + ffmpeg + libplacebo + harfbuzz + libass + shaderc + libdovi + MoltenVK + stable deps)"

# ---- 4. apply the Quven delta + inject the iOS SDK into the meson cross-file ----------
phase "4/7" "apply Quven delta + $SDK_NAME cross-files"
step "git apply $(basename "$PATCH")"
# A CRLF-rewritten checkout (Windows tools; invisible to git status under eol=lf) breaks git apply.
grep -q "$(printf '\r')" "$PATCH" && die "patch has CRLF line endings, restore it: git checkout -- $PATCH"
git apply --check --whitespace=nowarn "$PATCH" || die "failed to validate $PATCH against karelrooted @ $KAREL_SHA"
git apply --whitespace=nowarn "$PATCH" || die "failed to apply $PATCH against karelrooted @ $KAREL_SHA"
ok "delta applied (mpv shared+GL+audiounit, ffmpeg LGPL+securetransport, freetype png-off, libplacebo GL+lc++)"
# The harness writes 13.0 into the iOS and tvOS compile and link flags, the final link of mpv included.
sed -i '' "s/MIN_VERSION=\"13\.0\"/MIN_VERSION=\"$MIN_OS\"/" build.sh
grep -q "MIN_VERSION=\"$MIN_OS\"" build.sh || die "failed to set the harness minimum to $MIN_OS"
# The cross-file ships no -isysroot, so meson-generated objects default to the host (macOS). Inject
# the slice's SDK + min version into each compiler array (Python, not sed: the regex alternation
# (c|cpp|objc|objcpp) collides with a sed delimiter). Resolved per-machine, never hardcoded.
for arch in $ARCHS; do
step "injecting -isysroot + $MIN_FLAG into meson/$HARNESS_PLATFORM-$arch.txt"
SDK_PATH="$SDK_PATH" MIN_FLAG="$MIN_FLAG" MIN_OS="$MIN_OS" python3 - "meson/$HARNESS_PLATFORM-$arch.txt" <<'PY'
import os, re, sys
f = sys.argv[1]
extra = ", '-isysroot', '%s', '%s=%s'" % (os.environ["SDK_PATH"], os.environ["MIN_FLAG"], os.environ["MIN_OS"])
s = open(f).read()
missing = []
for comp in ("c", "cpp", "objc", "objcpp"):
    s, count = re.subn(rf"(^{comp} = \[.*?)\]", rf"\1{extra}]", s, count=1, flags=re.M)
    if count != 1:
        missing.append(comp)
if missing:
    raise SystemExit("cross-file compiler entries not found: " + ", ".join(missing))
open(f, "w").write(s)
PY
for comp in c cpp objc objcpp; do
  grep -Eq "^$comp = \\[.*-isysroot.*$MIN_FLAG=$MIN_OS" "meson/$HARNESS_PLATFORM-$arch.txt" \
    || die "failed to inject $SDK_NAME SDK flags into cross-file compiler entry: $comp ($arch)"
done
done
ok "cross-files target the $SDK_NAME SDK for every compile (incl. meson-generated sources)"

# ---- 4b. wire Vulkan (MoltenVK) + Dolby Vision (post-delta, like the Android build) ----------
phase "4b/7" "wire Vulkan (MoltenVK) + Dolby Vision"
step "generating scripts/shaderc-build ($CMAKE_SYSTEM cmake cross-compile)"
cat > scripts/shaderc-build <<'SHADERC'
#!/bin/sh -xe
cd $SRC/$1
BUILD=_build-$PLATFORM-$ARCH
rm -rf $BUILD
cmake -S . -B $BUILD -G Ninja \
	-DCMAKE_SYSTEM_NAME="$QUVEN_CMAKE_SYSTEM" \
	-DCMAKE_OSX_SYSROOT="$SDKPATH" \
	-DCMAKE_OSX_ARCHITECTURES="$ARCH" \
	-DCMAKE_OSX_DEPLOYMENT_TARGET="$QUVEN_MIN_OS" \
	-DCMAKE_INSTALL_PREFIX="$SCRATCH/$ARCH" \
	-DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
	-DBUILD_SHARED_LIBS=OFF \
	-DSHADERC_SKIP_TESTS=ON -DSHADERC_SKIP_EXAMPLES=ON -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
	-DSHADERC_ENABLE_SHARED_CRT=OFF \
	-DENABLE_GLSLANG_BINARIES=OFF -DSPIRV_SKIP_EXECUTABLES=ON
ninja -C $BUILD
ninja -C $BUILD install
pc="$SCRATCH/$ARCH/lib/pkgconfig"
[ -f "$pc/shaderc_combined.pc" ] && cp "$pc/shaderc_combined.pc" "$pc/shaderc.pc"
SHADERC
step "generating scripts/libdovi-build (cargo-c, Rust $RUST_TOOLCHAIN)"
cat > scripts/libdovi-build <<'LIBDOVI'
#!/bin/sh -xe
cd $SRC/$1
export IPHONEOS_DEPLOYMENT_TARGET="$QUVEN_MIN_OS" TVOS_DEPLOYMENT_TARGET="$QUVEN_MIN_OS"
command -v cargo-cinstall >/dev/null 2>&1 || { echo "libdovi: cargo-c not installed (cargo install cargo-c)" >&2; exit 1; }
eval "RUST_TARGET=\${QUVEN_RUST_TARGET_$ARCH}"
cargo +"$QUVEN_RUST_TOOLCHAIN" cinstall $QUVEN_RUST_BUILD_STD --release --target "$RUST_TARGET" \
	--library-type staticlib \
	--prefix / --destdir "$SCRATCH/$ARCH" \
	--libdir lib --includedir include --pkgconfigdir lib/pkgconfig \
	--manifest-path dolby_vision/Cargo.toml
LIBDOVI
step "generating scripts/spirv-cross-build ($CMAKE_SYSTEM cmake cross-compile, static)"
cat > scripts/spirv-cross-build <<'SPIRVCROSS'
#!/bin/sh -xe
cd $SRC/$1
BUILD=_build-$PLATFORM-$ARCH
rm -rf $BUILD
cmake -S . -B $BUILD -G Ninja \
	-DCMAKE_SYSTEM_NAME="$QUVEN_CMAKE_SYSTEM" \
	-DCMAKE_OSX_SYSROOT="$SDKPATH" \
	-DCMAKE_OSX_ARCHITECTURES="$ARCH" \
	-DCMAKE_OSX_DEPLOYMENT_TARGET="$QUVEN_MIN_OS" \
	-DCMAKE_INSTALL_PREFIX="$SCRATCH/$ARCH" \
	-DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
	-DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_STATIC=ON \
	-DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF
ninja -C $BUILD
ninja -C $BUILD install
# libplacebo's Metal backend consumes the static spirv-cross-c via pkg-config
# (its meson links the sibling archives explicitly from this libdir)
mkdir -p "$SCRATCH/$ARCH/lib/pkgconfig"
cat > "$SCRATCH/$ARCH/lib/pkgconfig/spirv-cross-c.pc" <<SPVCPC
prefix=$SCRATCH/$ARCH
libdir=$SCRATCH/$ARCH/lib
includedir=$SCRATCH/$ARCH/include/spirv_cross

Name: spirv-cross-c
Description: C API for SPIRV-Cross (static)
Version: 0.68.0
Libs: -L$SCRATCH/$ARCH/lib -lspirv-cross-c -lc++
Cflags: -I$SCRATCH/$ARCH/include/spirv_cross
SPVCPC
SPIRVCROSS
chmod +x scripts/shaderc-build scripts/libdovi-build scripts/spirv-cross-build
QUVEN_CMAKE_SYSTEM="$CMAKE_SYSTEM"; QUVEN_MIN_OS="$MIN_OS"
QUVEN_RUST_TOOLCHAIN="$RUST_TOOLCHAIN"; QUVEN_RUST_BUILD_STD="$RUST_BUILD_STD"
QUVEN_RUST_TARGET_arm64="${RUST_TARGET_arm64:-}"; QUVEN_RUST_TARGET_x86_64="${RUST_TARGET_x86_64:-}"
export QUVEN_CMAKE_SYSTEM QUVEN_MIN_OS QUVEN_RUST_TOOLCHAIN QUVEN_RUST_BUILD_STD QUVEN_RUST_TARGET_arm64 QUVEN_RUST_TARGET_x86_64
step "enabling Vulkan + shaderc + Dolby Vision in scripts/libplacebo-build and staging MoltenVK + vulkan.pc"
python3 - <<'PY'
from pathlib import Path
p = Path("scripts/libplacebo-build")
t = p.read_text()
old = "-Dvulkan=disabled -Dopengl=enabled"
# vk-proc-addr forced on: mpv passes no get_proc_addr to pl_vk_inst_create, so libplacebo must link
# vkGetInstanceProcAddr (from the static MoltenVK) or the Vulkan instance fails at runtime.
new = "-Dvulkan=enabled -Dvk-proc-addr=enabled -Dopengl=enabled -Dshaderc=enabled -Ddovi=enabled -Dlibdovi=enabled -Dmetal=enabled"
if old not in t:
    raise SystemExit("libplacebo-build: expected GL-only vulkan flags not found")
t = t.replace(old, new, 1)
stage = (
    'mkdir -p "$SCRATCH/$ARCH/lib/pkgconfig" "$SCRATCH/$ARCH/include"\n'
    'cp "$MOLTENVK_LIB" "$SCRATCH/$ARCH/lib/libMoltenVK.a"\n'
    'cp -R "$MOLTENVK_STAGE/include/vulkan" "$MOLTENVK_STAGE/include/vk_video" "$MOLTENVK_STAGE/include/MoltenVK" "$SCRATCH/$ARCH/include/"\n'
    '_vkcore="$MOLTENVK_STAGE/include/vulkan/vulkan_core.h"\n'
    '_vkver=$(sed -n "s/.*VK_HEADER_VERSION \\([0-9][0-9]*\\).*/\\1/p" "$_vkcore" | head -1)\n'
    '_vkminor=$(sed -n "s/.*VK_HEADER_VERSION_COMPLETE VK_MAKE_API_VERSION(0, *1, *\\([0-9][0-9]*\\),.*/\\1/p" "$_vkcore" | head -1)\n'
    '[ -n "$_vkver" ] && [ -n "$_vkminor" ] || { echo "vulkan.pc: no header version in $_vkcore" >&2; exit 1; }\n'
    'cat > "$SCRATCH/$ARCH/lib/pkgconfig/vulkan.pc" <<VKPC\n'
    'Name: vulkan\n'
    'Description: Vulkan-on-Metal via MoltenVK\n'
    'Version: 1.$_vkminor.$_vkver\n'
    'Libs: -L$SCRATCH/$ARCH/lib -lMoltenVK -lc++ $QUVEN_VK_FRAMEWORKS\n'
    'Cflags: -I$SCRATCH/$ARCH/include\n'
    'VKPC\n'
)
marker = 'VKINC="$SRC/$1/3rdparty/Vulkan-Headers/include";'
if marker not in t:
    raise SystemExit("libplacebo-build: VKINC meson marker not found")
t = t.replace(marker, stage + marker, 1)
p.write_text(t)
print("libplacebo-build: vulkan+shaderc+dovi enabled, MoltenVK + vulkan.pc staged")
PY
step "enabling Vulkan + MoltenVK context in scripts/mpv-build"
python3 - <<'PY'
from pathlib import Path
p = Path("scripts/mpv-build")
t = p.read_text()
if "-Dvulkan=disabled" not in t:
    raise SystemExit("mpv-build: expected -Dvulkan=disabled not found")
# -Dlibcurl=disabled: mpv master's curl stream backend auto-detects the HOST Homebrew curl through
# the leaky cross pkg-config, but the iOS SDK ships no curl/curl.h, so the compile dies.
t = t.replace("-Dvulkan=disabled", "-Dvulkan=enabled -Dmoltenvk=enabled -Dmetal=enabled -Dlibcurl=disabled", 1)
# The harness stashes the mpv source after each build, which takes the wrapper's patches from the next architecture
# of a simulator slice; the acquisition already resets the source on every run.
stash = "cd $SRC/$1 && git stash && cd -"
if stash not in t:
    raise SystemExit("mpv-build: expected trailing git stash not found")
t = t.replace(stash, "", 1)
p.write_text(t)
print("mpv-build: vulkan+moltenvk enabled (moltenvk context patched into the mpv source by the wrapper), source kept between architectures")
PY
step "patching mpv source (fork base) for the MoltenVK gpu-context + libplacebo (utils_gen on Python 3.14, Metal EDR on tvOS)"
python3 - <<'PY'
from pathlib import Path

def patch(path, old, new, label, required=True):
    p = Path(path)
    t = p.read_text()
    if new in t:
        return
    if old not in t:
        if required:
            raise SystemExit("source patch target missing: %s (%s)" % (label, path))
        return
    p.write_text(t.replace(old, new, 1))

# libplacebo utils_gen.py: Python 3.14 ElementTree rejects a non-Element root; pass getroot().
# Fixed upstream in v7.360.1 (parses then passes tree.getroot()), so patch only the older shape.
if ".getroot()" not in Path("Vendor/libplacebo/src/vulkan/utils_gen.py").read_text():
    patch("Vendor/libplacebo/src/vulkan/utils_gen.py",
          "registry = VkXML(ET.parse(xmlfile))",
          "registry = VkXML(ET.parse(xmlfile).getroot())",
          "libplacebo utils_gen VkXML root")

# libplacebo Metal swapchain: CAMetalLayer's EDR members are unavailable on tvOS, whatever the version check says;
# tvOS reaches HDR through the display mode, so the layer keeps its standard range there.
patch("Vendor/libplacebo/src/metal/swapchain.m",
      "#if TARGET_OS_OSX\n        layer.wantsExtendedDynamicRangeContent = edr;\n",
      "#if TARGET_OS_TV\n        (void) edr;\n#elif TARGET_OS_OSX\n        layer.wantsExtendedDynamicRangeContent = edr;\n",
      "libplacebo Metal swapchain EDR switch on tvOS")
patch("Vendor/libplacebo/src/metal/swapchain.m",
      "        if (@available(macOS 10.15, iOS 16.0, tvOS 16.0, *)) {\n            CAEDRMetadata *metadata = nil;",
      "#if !TARGET_OS_TV\n        if (@available(macOS 10.15, iOS 16.0, *)) {\n            CAEDRMetadata *metadata = nil;",
      "libplacebo Metal swapchain EDR metadata on tvOS")
patch("Vendor/libplacebo/src/metal/swapchain.m",
      "            layer.EDRMetadata = metadata;\n        }\n",
      "            layer.EDRMetadata = metadata;\n        }\n#endif\n",
      "libplacebo Metal swapchain EDR metadata end on tvOS")

# karelrooted MoltenVK gpu-context, retargeted onto the fork base (meson.options + a 'darwin' var,
# ra_ctx_params instead of the pre-0.41 ra_vk_ctx_params; anchors re-verified on the fork pin).
patch("Vendor/mpv/meson.options",
      "option('videotoolbox-pl', type: 'feature', value: 'auto', description: 'Videotoolbox with libplacebo')\n",
      "option('videotoolbox-pl', type: 'feature', value: 'auto', description: 'Videotoolbox with libplacebo')\n"
      "option('moltenvk', type: 'feature', value: 'auto', description: 'Moltenvk context')\n",
      "mpv meson.options moltenvk")
patch("Vendor/mpv/video/out/vulkan/common.h",
      "#include <libplacebo/vulkan.h>",
      "#if HAVE_MOLTENVK\n#include <MoltenVK/mvk_vulkan.h>\n#endif\n"
      "#include <libplacebo/vulkan.h>",
      "mpv common.h moltenvk include")
patch("Vendor/mpv/video/out/gpu/context.c",
      "extern const struct ra_ctx_fns ra_ctx_vulkan_mac;\n",
      "extern const struct ra_ctx_fns ra_ctx_vulkan_mac;\n"
      "extern const struct ra_ctx_fns ra_ctx_vulkan_moltenvk;\n",
      "mpv context.c moltenvk extern")
patch("Vendor/mpv/video/out/gpu/context.c",
      "#if HAVE_ANDROID\n    &ra_ctx_vulkan_android,",
      "#if HAVE_MOLTENVK\n    &ra_ctx_vulkan_moltenvk,\n#endif\n"
      "#if HAVE_ANDROID\n    &ra_ctx_vulkan_android,",
      "mpv context.c moltenvk register")
patch("Vendor/mpv/meson.build",
      "features += {'vk-khr-display':",
      "if darwin\n"
      "    moltenvk = get_option('moltenvk').require(\n"
      "        features['vulkan'],\n"
      "        error_message: 'vulkan or moltenvk header could not be found!',\n"
      "    )\n"
      "    features += {'moltenvk': moltenvk.allowed()}\n"
      "    if features['vulkan'] and features['moltenvk']\n"
      "        sources += files('video/out/vulkan/context_moltenvk.m')\n"
      "    endif\n"
      "endif\n\n"
      "features += {'vk-khr-display':",
      "mpv meson.build moltenvk feature")

Path("Vendor/mpv/video/out/vulkan/context_moltenvk.m").write_text(r'''/*
 * This file is part of mpv.
 *
 * mpv is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * mpv is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with mpv.  If not, see <http://www.gnu.org/licenses/>.
 */

#include <CoreGraphics/CoreGraphics.h>
#include <QuartzCore/CAMetalLayer.h>
#include <MoltenVK/mvk_vulkan.h>

#include "common.h"
#include "context.h"
#include "utils.h"

struct priv {
    struct mpvk_ctx vk;
    CAMetalLayer *layer;
};

static void moltenvk_uninit(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    ra_vk_ctx_uninit(ctx);
    mpvk_uninit(&p->vk);
}

static bool moltenvk_init(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv = talloc_zero(ctx, struct priv);
    struct mpvk_ctx *vk = &p->vk;
    int msgl = ctx->opts.probing ? MSGL_V : MSGL_ERR;

    if (ctx->vo->opts->WinID == -1) {
        MP_MSG(ctx, msgl, "WinID missing\n");
        goto fail;
    }

    if (!mpvk_init(vk, ctx, VK_EXT_METAL_SURFACE_EXTENSION_NAME))
        goto fail;

    p->layer = (__bridge CAMetalLayer *)(intptr_t)ctx->vo->opts->WinID;
    VkMetalSurfaceCreateInfoEXT info = {
         .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
         .pLayer = p->layer,
    };

    struct ra_ctx_params params = {0};

    VkInstance inst = vk->vkinst->instance;
    VkResult res = vkCreateMetalSurfaceEXT(inst, &info, NULL, &vk->surface);
    if (res != VK_SUCCESS) {
        MP_MSG(ctx, msgl, "Failed creating MoltenVK surface\n");
        goto fail;
    }

    if (!ra_vk_ctx_init(ctx, vk, params, VK_PRESENT_MODE_FIFO_KHR))
        goto fail;

    return true;
fail:
    moltenvk_uninit(ctx);
    return false;
}

static bool moltenvk_reconfig(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    CGSize s = p->layer.drawableSize;
    ra_vk_ctx_resize(ctx, s.width, s.height);
    return true;
}

static int moltenvk_control(struct ra_ctx *ctx, int *events, int request, void *arg)
{
    return VO_NOTIMPL;
}

const struct ra_ctx_fns ra_ctx_vulkan_moltenvk = {
    .type           = "vulkan",
    .name           = "moltenvk",
    .description    = "iOS/MoltenVK",
    .reconfig       = moltenvk_reconfig,
    .control        = moltenvk_control,
    .init           = moltenvk_init,
    .uninit         = moltenvk_uninit,
};
''')
print("mpv fork base: moltenvk gpu-context patched in; libplacebo utils_gen Python 3.14 fix applied")
PY
grep -q -- '-Dvulkan=enabled' scripts/mpv-build || die "failed to enable Vulkan in scripts/mpv-build"
grep -q -- '-Dmetal=enabled' scripts/mpv-build || die "failed to enable Metal in scripts/mpv-build"
grep -q -- '-Dvulkan=enabled' scripts/libplacebo-build || die "failed to enable Vulkan in scripts/libplacebo-build"
grep -q -- '-Dmetal=enabled' scripts/libplacebo-build || die "failed to enable Metal in scripts/libplacebo-build"
grep -q -- '-Dvk-proc-addr=enabled' scripts/libplacebo-build || die "failed to enable vk-proc-addr in scripts/libplacebo-build"
ok "Vulkan (MoltenVK) + Dolby Vision wired (shaderc + libdovi + moltenvk context)"

# ---- 5. build. karelrooted's build.sh SWALLOWS sub-errors — verify the artifact, not $? ----
phase "5/7" "compile $ARCHS (this is the long, CPU-heavy step)"
SCRATCH="build/scratch-$HARNESS_PLATFORM"
dependency_artifacts_ready() {  # <arch>
  libdir="$SCRATCH/$1/lib"
  for artifact in \
    "$libdir/libavcodec.a" \
    "$libdir/libavformat.a" \
    "$libdir/libavutil.a" \
    "$libdir/libavfilter.a" \
    "$libdir/libswresample.a" \
    "$libdir/libswscale.a" \
    "$libdir/libass.a" \
    "$libdir/libplacebo.a" \
    "$libdir/libspirv-cross-c.a" \
    "$libdir/libdav1d.a" \
    "$libdir/libfreetype.a" \
    "$libdir/libfribidi.a" \
    "$libdir/libharfbuzz.a" \
    "$libdir/liblcms2.a" \
    "$libdir/libuchardet.a" \
    "$libdir/pkgconfig/libass.pc" \
    "$libdir/pkgconfig/libplacebo.pc"; do
    [ -f "$artifact" ] || return 1
  done
}
all_dependency_artifacts_ready() {
  for arch in $ARCHS; do dependency_artifacts_ready "$arch" || return 1; done
}
EFFECTIVE_BUILD_LIBS="$BUILD_LIBS"
if [ "$DEV_MODE" -eq 1 ]; then
  step "dev mode keeps $SCRATCH so ninja can reuse mpv objects"
  # An explicit BUILD_LIBS is a request to rebuild those exact libraries; the
  # artifacts-ready shortcut must not silently narrow it back down to mpv
  # (a pin bump would then link stale dependency archives).
  if [ -n "$BUILD_LIBS_EXPLICIT" ]; then
    note "BUILD_LIBS set explicitly; building: $BUILD_LIBS"
  elif all_dependency_artifacts_ready; then
    EFFECTIVE_BUILD_LIBS="mpv"
    ok "dev cache dependency artifacts found; rebuilding mpv only"
  else
    note "dev cache dependency artifacts are missing; first dev run will build the full dependency set"
  fi
else
  step "clean build dir $SCRATCH (avoids meson 'already configured' on release re-runs)"
  rm -rf "${SCRATCH:?}"
fi
export PATH="$HOME/.cargo/bin:/usr/local/bin:$PATH"
export QUVEN_DEV_INCREMENTAL="$DEV_MODE"
DYLIBS=()
for arch in $ARCHS; do
  # build.sh swallows sub-errors, so a PRIOR run's dylib in the scratch would pass every artifact
  # check after a silently-failed mpv build. Remove it up front: a swallowed failure then leaves no
  # dylib and the per-library self-diagnosis below fires instead of staging a stale artifact.
  rm -f "${SCRATCH:?}/${arch:?}/lib/libmpv.2.dylib" "${SCRATCH:?}/${arch:?}/mpv/libmpv.2.dylib"
  # The mpv meson build dir must not survive a pin bump either: `meson setup --reconfigure`
  # validates -D options against the SAVED configuration, so an option that did not exist at the
  # old pin (e.g. -Dmetal) dies with "Unknown option" instead of being re-read from the source.
  rm -rf "${SCRATCH:?}/${arch:?}/mpv"
  BUILDLOG="$WORKDIR/build-${HARNESS_PLATFORM}-${arch}.log"
  step "building $arch, in dependency order: $EFFECTIVE_BUILD_LIBS"
  if [ "$QUIET_BUILD" -eq 1 ]; then
    note "compiler output -> $BUILDLOG (--quiet-build)"
    bash build.sh -p "$HARNESS_PLATFORM" -a "$arch" -l "$EFFECTIVE_BUILD_LIBS" > "$BUILDLOG" 2>&1 || true
  else
    bash build.sh -p "$HARNESS_PLATFORM" -a "$arch" -l "$EFFECTIVE_BUILD_LIBS" 2>&1 | tee "$BUILDLOG" || true
  fi
  LIBDIR="$SCRATCH/$arch/lib"
  step "built static archives ($arch): $(find "$LIBDIR" -name '*.a' 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' ')"
  DYLIB="$LIBDIR/libmpv.2.dylib"
  if [ ! -f "$DYLIB" ]; then
    # build.sh swallows per-library errors, so self-diagnose: show which library failed and its first
    # real compiler/configure error — the cause in your face, no log-spelunking.
    printf '\n\033[1;31m  BUILD FAILED (%s) — per-library status:\033[0m\n' "$arch" >&2
    for L in $BUILD_LIBS; do
      case "$L" in
        mpv) want="libmpv.2.dylib";; ffmpeg) want="libavcodec.a";; libplacebo) want="libplacebo.a";;
        libass) want="libass.a";; libdav1d) want="libdav1d.a";; littlecms) want="liblcms2.a";;
        libdovi) want="libdovi.a";; spirv-cross) want="libspirv-cross-c.a";;
        *) want="lib${L}.a";; esac
      if ls "$LIBDIR/$want" >/dev/null 2>&1; then printf '    \033[0;32m   built   %s\033[0m\n' "$L" >&2
      else printf '    \033[1;31m   FAILED  %s  (no %s)\033[0m\n' "$L" "$want" >&2; fi
    done
    printf '\n  first real error(s) in the compiler log:\n' >&2
    grep -nE 'fatal error:|error:|configure: error|ERROR:|not found using|were not met|Unknown option|ninja: build stopped|Undefined symbols|clang: error|ld: ' "$BUILDLOG" 2>/dev/null \
      | grep -ivE 'has_function|hfker|warning|found: (YES|NO)|-Werror' | head -8 | sed 's/^/      /' >&2 || true
    die "no libmpv produced for $arch — failing library + first error shown above; full compiler log: $BUILDLOG"
  fi
  ok "linked $DYLIB ($(du -h "$DYLIB" | cut -f1), self-contained dynamic libmpv)"
  LIBASS_PC="$LIBDIR/pkgconfig/libass.pc"
  [ -f "$LIBASS_PC" ] || die "missing libass pkg-config metadata: $LIBASS_PC"
  grep -q -- '-framework CoreText' "$LIBASS_PC" || die "libass was not built with CoreText framework linkage ($arch)"
  grep -q -- '-framework CoreFoundation' "$LIBASS_PC" || die "libass was not built with CoreFoundation framework linkage ($arch)"
  ok "libass CoreText font provider linked ($arch)"
  DYLIBS+=("$DYLIB")
done
FIRST_ARCH="${ARCHS%% *}"

# ---- 6. package the slice as a self-contained dynamic framework ----------------------
phase "6/7" "package $FW_NAME.framework for $SLICE_ID"
PKG="$WORKDIR/pkg"; FW="$PKG/$FW_NAME.framework"
rm -rf "${PKG:?}"; mkdir -p "$FW/Headers" "$FW/Modules"
step "join ${#DYLIBS[@]} architecture(s) -> $FW_NAME.framework/$FW_NAME + set install_name @rpath"
lipo -create "${DYLIBS[@]}" -output "$FW/$FW_NAME" || die "lipo could not join $ARCHS"
install_name_tool -id "@rpath/$FW_NAME.framework/$FW_NAME" "$FW/$FW_NAME"
# A simulator slice ships in no app and holds two architectures, whose local symbols take it past the 100 MB a Git
# host accepts. Device slices keep theirs, which crash reports are read with. Stripping voids the ad hoc signature.
case "$SDK_NAME" in
  *simulator)
    strip -x "$FW/$FW_NAME" || die "could not strip the simulator binary"
    codesign --force --sign - "$FW/$FW_NAME" || die "could not sign the stripped simulator binary"
    ;;
esac
step "stage public headers + module map ($(ls "$SCRATCH/$FIRST_ARCH/include/mpv/" | tr '\n' ' '))"
cp "$SCRATCH/$FIRST_ARCH/include/mpv/"*.h "$FW/Headers/"
{
  echo "framework module $FW_NAME {"
  for h in client render render_gl stream_cb; do echo "    header \"$h.h\""; done
  echo "    export *"; echo "}"
} > "$FW/Modules/module.modulemap"
step "write Info.plist (FMWK, $BUNDLE_ID, v${V_MPV#v}, $BUNDLE_PLATFORM, min $MIN_OS)"
cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$FW_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$FW_NAME</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>${V_MPV#v}</string>
  <key>CFBundleVersion</key><string>${V_MPV#v}</string>
  <key>MinimumOSVersion</key><string>$MIN_OS</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$BUNDLE_PLATFORM</string></array>
</dict></plist>
PLIST
LICENSE_TMP="$PKG/LICENSE"
step "stage license texts for mpv, FFmpeg, and static dependency graph"
: > "$LICENSE_TMP"
# Every library linked into the framework, the shader compiler, the Dolby Vision mapper and MoltenVK included.
for dep in Vendor/mpv Vendor/ffmpeg Vendor/libplacebo Vendor/libass Vendor/libdav1d Vendor/freetype Vendor/fribidi Vendor/harfbuzz Vendor/littlecms Vendor/uchardet \
           Vendor/shaderc Vendor/shaderc/third_party/glslang Vendor/shaderc/third_party/spirv-tools Vendor/shaderc/third_party/spirv-headers \
           Vendor/spirv-cross Vendor/libdovi/dolby_vision "$MOLTENVK_STAGE"; do
  found=0
  for L in "$dep"/LICENSE "$dep"/LICENSE.* "$dep"/COPYING "$dep"/COPYING.LGPL* "$dep"/COPYING.LESSER* "$dep"/COPYRIGHT* "$dep"/Copyright* "$dep"/NOTICE*; do
    [ -f "$L" ] || continue
    case "$(basename "$L")" in
      *GPL*)
        case "$(basename "$L")" in
          *LGPL*) ;;
          *) continue ;;
        esac
        ;;
    esac
    found=1
    { echo "===== ${L/#$MOLTENVK_STAGE/MoltenVK} ====="; cat "$L"; echo; } >> "$LICENSE_TMP"
  done
  [ "$found" -eq 1 ] || die "missing license files for $dep"
done
normalize_license_bundle "$LICENSE_TMP"
ok "packaged $FW ($(du -sh "$FW" | cut -f1))"

# ---- 7. HARD VERIFY the packaged slice, then stage it beside the others (fail closed) ----
phase "7/7" "verify packaged slice and stage it (fail closed)"
BIN="$FW/$FW_NAME"
[ -f "$BIN" ] || die "framework has no $FW_NAME binary"
FILE_OUT="$(file "$BIN")"
grep -q "dynamically linked shared library" <<<"$FILE_OUT" || die "$FW_NAME is not a dynamic library: $FILE_OUT"
BUILT_ARCHS="$(lipo -archs "$BIN" | tr ' ' '\n' | sort | xargs)"
WANTED_ARCHS="$(tr ' ' '\n' <<<"$ARCHS" | sort | xargs)"
[ "$BUILT_ARCHS" = "$WANTED_ARCHS" ] || die "$FW_NAME holds [$BUILT_ARCHS], expected [$WANTED_ARCHS]"
ok "Mach-O dynamic library for $BUILT_ARCHS"
# NB: read each tool's output into a variable and match with a here-string, NOT `tool | grep -q`.
# Under `set -o pipefail`, grep -q closes the pipe on its first match, the producer gets SIGPIPE, and
# pipefail then reports the pipe as failed even though the match WAS found — a false negative.
VTOOL_OUT="$(vtool -show "$BIN" 2>/dev/null)"
VTOOL_PLATFORMS="$(awk '$1 == "platform" {print $2}' <<<"$VTOOL_OUT" | sort -u | xargs)"
[ "$VTOOL_PLATFORMS" = "$VTOOL_PLATFORM" ] || die "$FW_NAME is built for [$VTOOL_PLATFORMS], expected $VTOOL_PLATFORM"
ok "platform $VTOOL_PLATFORM (min $(awk '/minos/{print $2; exit}' <<<"$VTOOL_OUT"))"
[ "$(otool -D "$BIN" | tail -1)" = "@rpath/$FW_NAME.framework/$FW_NAME" ] || die "wrong install_name (not @rpath)"
ok "install_name @rpath/$FW_NAME.framework/$FW_NAME (embeddable dynamic framework)"
OTOOL_LIBS="$(otool -L "$BIN" 2>/dev/null)"
grep -q 'CoreText.framework/CoreText' <<<"$OTOOL_LIBS" || die "$FW_NAME is not linked to CoreText"
grep -q 'CoreFoundation.framework/CoreFoundation' <<<"$OTOOL_LIBS" || die "$FW_NAME is not linked to CoreFoundation"
ok "links CoreText/CoreFoundation for libass system fonts"
# The binary and the framework's Info.plist must claim the same system.
for arch in $ARCHS; do
  CLAIMED="$(otool -arch "$arch" -l "$BIN" | awk '/LC_BUILD_VERSION/{found=1} found && $1 == "minos" {print $2; exit}')"
  [ "$CLAIMED" = "$MIN_OS" ] || die "the $arch binary claims system ${CLAIMED:-unknown}, not $MIN_OS"
done
ok "claims system $MIN_OS on every architecture"
STRS="$(strings "$BIN")"
grep -q "FFmpeg version ${V_FFMPEG}" <<<"$STRS" || die "does not embed FFmpeg ${V_FFMPEG}"
ok "embeds FFmpeg ${V_FFMPEG}"
grep -q -- '--enable-version3' <<<"$STRS" || die "FFmpeg configure string is missing --enable-version3"
ok "FFmpeg configure enables LGPLv3-compatible version3"
grep -q -- '--disable-gpl' <<<"$STRS" || die "FFmpeg configure string is missing --disable-gpl"
grep -q -- '--disable-nonfree' <<<"$STRS" || die "FFmpeg configure string is missing --disable-nonfree"
ok "FFmpeg configure explicitly disables GPL and nonfree code"
grep -q -- '--enable-iconv' <<<"$STRS" || die "FFmpeg configure string is missing --enable-iconv"
if grep -q -- '--disable-iconv' <<<"$STRS"; then
  die "FFmpeg configure string still disables iconv"
fi
ok "FFmpeg configure enables iconv for non-UTF8 subtitle conversion"
grep -q -- '--enable-videotoolbox' <<<"$STRS" || die "FFmpeg configure string is missing --enable-videotoolbox"
ok "FFmpeg configure enables VideoToolbox hardware decoding"
grep -q -- '--enable-decoders' <<<"$STRS" || die "FFmpeg configure string is missing --enable-decoders"
ok "FFmpeg configure enables the full LGPL decoder set"
grep -q -- '--enable-demuxer=mpegts' <<<"$STRS" || die "FFmpeg configure string is missing --enable-demuxer=mpegts"
ok "FFmpeg configure enables MPEG-TS demuxing"
grep -q -- '--enable-demuxer=mpegps' <<<"$STRS" || die "FFmpeg configure string is missing --enable-demuxer=mpegps"
ok "FFmpeg configure enables MPEG-PS demuxing"
grep -q -- '--enable-filter=dynaudnorm' <<<"$STRS" || die "FFmpeg configure string is missing --enable-filter=dynaudnorm"
ok "FFmpeg configure enables dynaudnorm"
if grep -q -- '--disable-decoders' <<<"$STRS"; then
  die "FFmpeg configure string still disables decoders"
fi
MPV_VERSION_RE="${V_MPV#v}"
MPV_VERSION_RE="${MPV_VERSION_RE//./\\.}"
grep -Eq "mpv v?$MPV_VERSION_RE|mpv $MPV_VERSION_RE" <<<"$STRS" || die "does not embed mpv ${V_MPV#v}"
ok "embeds mpv ${V_MPV#v}"
grep -Eq -- '--enable-gpl|--enable-nonfree|libx264|libx265' <<<"$STRS" \
  && die "FFmpeg is GPL/nonfree-tainted — not LGPL-clean" || true
ok "LGPL-clean (no --enable-gpl / --enable-nonfree / x264 / x265)"
grep -qi 'coretext' <<<"$STRS" || die "libass CoreText provider string is missing from $FW_NAME"
ok "embeds libass CoreText provider"
grep -q 'VideoToolbox.framework/VideoToolbox' <<<"$OTOOL_LIBS" || die "$FW_NAME is not linked to VideoToolbox"
grep -q 'CoreVideo.framework/CoreVideo' <<<"$OTOOL_LIBS" || die "$FW_NAME is not linked to CoreVideo for mpv VT-GL hwdec"
grep -q 'OpenGLES.framework/OpenGLES' <<<"$OTOOL_LIBS" || die "$FW_NAME is not linked to OpenGLES for mpv VT-GL hwdec"
ok "links VideoToolbox/CoreVideo/OpenGLES for mpv VideoToolbox GL interop"
grep -q 'iOS VT-GL plane %d uses GLES3 texture format' <<<"$STRS" \
  || die "missing iOS VT-GL GLES3 texture-format marker"
grep -q 'iOS VT-GL p010 plane %d GL_EXT_texture_norm16' <<<"$STRS" \
  || die "missing iOS VT-GL p010 norm16 diagnostic marker"
grep -q 'iOS VT-GL p010 plane %d uses GLES3 integer texture format' <<<"$STRS" \
  || die "missing iOS VT-GL p010 integer texture-format marker"
grep -q 'highp usampler2D' <<<"$STRS" \
  || die "missing GLES integer sampler shader marker"
grep -q 'use_integer fix for plane %d' <<<"$STRS" \
  || die "missing mpv integer texture normalization shader marker"
grep -q 'VideoToolbox chroma texture swizzle' <<<"$STRS" \
  || die "missing iOS VT-GL chroma swizzle diagnostic marker"
ok "embeds iOS VT-GL GLES3 RG/norm16/integer texture selection and chroma diagnostics"
for decoder_marker in \
  pgssub \
  truehd \
  mlp \
  ccaption \
  sami \
  microdvd \
  mpl2 \
  pjs \
  realtext \
  jacosub \
  amrnb \
  amrwb \
  mpegts \
  mpegps \
  dynaudnorm \
  prores \
  dnxhd \
  ffv1 \
  dvvideo \
  huffyuv \
  utvideo \
  magicyuv \
  cfhd \
  vvc; do
  grep -qi "$decoder_marker" <<<"$STRS" || die "missing FFmpeg marker in strings: $decoder_marker"
  ok "strings contains $decoder_marker FFmpeg marker"
done
SYMS="$(nm -gU "$BIN" 2>/dev/null)"
UNDEFINED_SYMS="$(nm -u "$BIN" 2>/dev/null)"
for vt_gl_symbol in \
  _CVOpenGLESTextureCacheCreate \
  _CVOpenGLESTextureCacheCreateTextureFromImage \
  _CVOpenGLESTextureCacheFlush; do
  grep -q "${vt_gl_symbol}\$" <<<"$UNDEFINED_SYMS" || die "missing mpv VideoToolbox GL interop symbol: $vt_gl_symbol"
  ok "embeds VT-GL interop reference $vt_gl_symbol"
done
for metal_symbol in \
  _pl_mtl_create \
  _pl_mtl_create_swapchain \
  _pl_mtl_get; do
  grep -q "${metal_symbol}\$" <<<"$SYMS" || die "missing libplacebo Metal backend symbol: $metal_symbol"
  ok "embeds native Metal backend symbol $metal_symbol"
done
for decoder_symbol in \
  _ff_pgssub_decoder \
  _ff_truehd_decoder \
  _ff_mlp_decoder \
  _ff_ccaption_decoder \
  _ff_sami_decoder \
  _ff_microdvd_decoder \
  _ff_mpl2_decoder \
  _ff_pjs_decoder \
  _ff_realtext_decoder \
  _ff_jacosub_decoder \
  _ff_amrnb_decoder \
  _ff_amrwb_decoder \
  _ff_prores_decoder \
  _ff_dnxhd_decoder \
  _ff_ffv1_decoder \
  _ff_dvvideo_decoder \
  _ff_huffyuv_decoder \
  _ff_utvideo_decoder \
  _ff_magicyuv_decoder \
  _ff_cfhd_decoder \
  _ff_vvc_decoder; do
  grep -q "${decoder_symbol}\$" <<<"$SYMS" || die "missing FFmpeg decoder symbol: $decoder_symbol"
  ok "embeds $decoder_symbol"
done
for sym in _mpv_create _mpv_render_context_create _mpv_render_context_render; do
  grep -q "${sym}\$" <<<"$SYMS" || die "missing exported symbol: $sym"
  ok "exports $sym"
done
step "stage $SLICE_ID into $STAGE/$FW_NAME.xcframework beside the slices already staged"
mkdir -p "$STAGE"
# Slices build side by side, each in its own work tree: one writer rebuilds the xcframework at a time.
STAGE_LOCK="$STAGE/.stage.lock"
until mkdir "$STAGE_LOCK" 2>/dev/null; do
  note "waiting for another slice to finish staging ($STAGE_LOCK)"
  sleep 5
done
trap 'rmdir "$STAGE_LOCK" 2>/dev/null || true' EXIT
KEPT="$PKG/kept"
rm -rf "${KEPT:?}"; mkdir -p "$KEPT"
XC_ARGS=(-framework "$FW")
if [ -d "$STAGE/$FW_NAME.xcframework" ]; then
  for slice in "$STAGE/$FW_NAME.xcframework"/*/; do
    slice_id="$(basename "$slice")"
    [ "$slice_id" = "$SLICE_ID" ] && continue
    [ -d "$slice/$FW_NAME.framework" ] || continue
    mkdir -p "$KEPT/$slice_id"
    cp -R "$slice/$FW_NAME.framework" "$KEPT/$slice_id/"
    XC_ARGS+=(-framework "$KEPT/$slice_id/$FW_NAME.framework")
    note "keeping staged slice $slice_id"
  done
fi
XC_TMP="$PKG/$FW_NAME.xcframework"
xcodebuild -create-xcframework "${XC_ARGS[@]}" -output "$XC_TMP" || die "xcodebuild -create-xcframework failed"
XC_LIBRARIES="$(plutil -extract AvailableLibraries xml1 -o - "$XC_TMP/Info.plist")"
grep -q "<string>$SLICE_ID</string>" <<<"$XC_LIBRARIES" || die "assembled xcframework lists no $SLICE_ID library"
ok "assembled $FW_NAME.xcframework with $(grep -c '<key>LibraryIdentifier</key>' <<<"$XC_LIBRARIES") slice(s)"
STAGED_XC_TMP="$STAGE/.$FW_NAME.xcframework.tmp.$$"
STAGED_LICENSE_TMP="$STAGE/.LICENSE.tmp.$$"
rm -rf "${STAGED_XC_TMP:?}"
cp -R "$XC_TMP" "$STAGED_XC_TMP"
cp "$LICENSE_TMP" "$STAGED_LICENSE_TMP"
rm -rf "${STAGE:?}/${FW_NAME:?}.xcframework"
mv "$STAGED_XC_TMP" "$STAGE/$FW_NAME.xcframework"
mv "$STAGED_LICENSE_TMP" "$STAGE/LICENSE"
rmdir "$STAGE_LOCK"; trap - EXIT

phase "done" "SUCCESS in $(_elapsed)"
note "staged   : $STAGE/$FW_NAME.xcframework ($(du -sh "$STAGE/$FW_NAME.xcframework" | cut -f1)): $(ls "$STAGE/$FW_NAME.xcframework" | grep -v Info.plist | xargs)"
note "verified : $SLICE_ID ($BUILT_ARCHS) dynamic, $VTOOL_PLATFORM, @rpath, FFmpeg $V_FFMPEG, LGPL, render API exported"
note "next     : the device gate of the head that ships this slice"
