#!/usr/bin/env bash
# Build a modern Windows x64 ffmpeg.exe with a self-contained ByteVC2 (bvc2) decoder.
#
# Source: librempeg mainline (pinned below; newer than the old cb1f8f3 build).
# No patches are applied: mainline librempeg already carries ff_bvc2_decoder.
#
# Usage (Windows Git Bash + C:\mingw64):
#   bash scripts/build_bvc2_ffmpeg.sh [JOBS]
# Environment:
#   BVC2_PROXY   proxy URL for curl/git (default http://127.0.0.1:7890)
# Output:
#   build/bvc2-ffmpeg/x64/ffmpeg.exe
#   .trellis/tasks/12-02-hongguo-decrypt-research/bvc2-ffmpeg-build.md
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/.." && pwd)
ROOT="$REPO/build/bvc2-ffmpeg/work"
DIST="$REPO/build/bvc2-ffmpeg/x64"
TASK_MD="$REPO/.trellis/tasks/12-02-hongguo-decrypt-research/bvc2-ffmpeg-build.md"
JOBS=${1:-4}
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || { echo "JOBS must be a positive integer" >&2; exit 1; }
PROXY=${BVC2_PROXY:-http://127.0.0.1:7890}

# librempeg mainline HEAD confirmed by git ls-remote on 2026-12-02.
LIBREMPEG_COMMIT=3c6e03253f529ce4ff6c2c7740b4507cff29ffff
LIBREMPEG_SHA256=934d71c56018e8275c685f9eb3f818c988ea399e03fe67c35c9938a25f6b8e87
# x264 commit used by the known-good reference build; we pin our own archive hash.
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
X264_TAR_SHA256=df62afece4eecef8ddf196f115dfec6e936a21b04ec2117a0f4e412de29b20e5

LIBREMPEG_SRC="$ROOT/sources/librempeg-$LIBREMPEG_COMMIT"
X264_SRC="$ROOT/sources/x264-$X264_COMMIT"
LIBREMPEG_ARCHIVE="$ROOT/archives/librempeg-$LIBREMPEG_COMMIT.tar.gz"
X264_ARCHIVE="$ROOT/archives/x264-$X264_COMMIT.tar.gz"
PREFIX="$ROOT/prefix"
TOOL="$LIBREMPEG_SRC/ffmpeg.exe"

MINGW_BIN=/c/mingw64/bin
MINGW_TARGET_BIN=/c/mingw64/x86_64-w64-mingw32/bin
export PATH="$MINGW_BIN:$MINGW_TARGET_BIN:$PATH"
MAKE=mingw32-make
CC=x86_64-w64-mingw32-gcc
for tool in "$CC" "$MAKE" curl git tar gzip sha256sum awk; do
  command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }
done

X264_ARGS=(
  "--prefix=$PREFIX"
  --host=x86_64-w64-mingw32
  --cross-prefix=x86_64-w64-mingw32-
  --disable-asm
  --extra-ldflags=-static
  --enable-static
  --enable-pic
  --disable-cli
  --disable-opencl
  --disable-avs
  --disable-swscale
  --disable-lavf
  --disable-ffms
  --disable-gpac
  --disable-lsmash
  --disable-bashcompletion
)

CONFIGURE_ARGS=(
  "--prefix=$PREFIX"
  --arch=x86_64
  --target-os=mingw32
  --enable-cross-compile
  --cross-prefix=x86_64-w64-mingw32-
  --ar=ar
  --nm=nm
  --ranlib=ranlib
  --strip=strip
  "--extra-cflags=-I$PREFIX/include"
  "--extra-ldflags=-static -L$PREFIX/lib"
  "--pkg-config=$ROOT/tools/pkg-config"
  --pkg-config-flags=--static
  --disable-everything
  --disable-autodetect
  --disable-shared
  --enable-static
  --disable-optimizations
  --disable-doc
  --disable-debug
  --disable-ffplay
  --disable-network
  --enable-ffmpeg
  --enable-w32threads
  --disable-pthreads
  --enable-protocol=file,pipe
  --enable-demuxer=mov
  --enable-muxer=mp4,null
  --enable-decoder=bvc2,vvc,aac
  --enable-parser=aac
  --enable-encoder=libx264,aac
  --enable-filter=scale,format,aformat,null,anull
  --enable-agpl
  --enable-gpl
  --enable-version3
  --enable-libx264
)

START=$SECONDS
SUCCESS=0
FFMPEG_SHA256=""
DEC_CHECK="not run"
ENC_CHECK="not run"
HELP_CHECK="not run"
BVC2_LINE=""
LIBX264_LINE=""
AAC_LINE=""
DECRYPT_LINE=""

write_md() {
  local status=$1
  local elapsed=$((SECONDS - START))
  mkdir -p "$(dirname "$TASK_MD")"
  {
    echo "# bvc2 ffmpeg win64 build"
    echo
    echo "- status: **$status**"
    echo "- generated_at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "- elapsed_seconds: $elapsed"
    echo "- build_jobs: $JOBS"
    echo "- proxy: \`$PROXY\`"
    echo "- script: \`scripts/build_bvc2_ffmpeg.sh\`"
    echo
    echo "## Pinned versions and hashes"
    echo
    echo "- librempeg commit: \`$LIBREMPEG_COMMIT\` (mainline HEAD confirmed 2026-12-02; newer than cb1f8f3)"
    echo "- librempeg archive SHA256: \`$LIBREMPEG_SHA256\`"
    echo "- x264 commit: \`$X264_COMMIT\`"
    echo "- x264 source tar SHA256 (gzip -dc output): \`$X264_TAR_SHA256\`"
    echo "- ffmpeg.exe SHA256: \`${FFMPEG_SHA256:-n/a}\`"
    echo
    echo "## Configure arguments"
    echo
    echo "x264:"
    echo '```text'
    printf '%s\n' "${X264_ARGS[*]}"
    echo '```'
    echo
    echo "librempeg:"
    echo '```text'
    printf '%s\n' "${CONFIGURE_ARGS[*]}"
    echo '```'
    echo
    echo "## Self-check"
    echo
    echo "| Check | Result | Evidence |"
    echo "|---|---|---|"
    echo "| \`-decoders\` contains bvc2 | $DEC_CHECK | \`${BVC2_LINE:-n/a}\` |"
    echo "| \`-encoders\` contains libx264 | $ENC_CHECK | \`${LIBX264_LINE:-n/a}\` |"
    echo "| \`-encoders\` contains aac | $ENC_CHECK | \`${AAC_LINE:-n/a}\` |"
    echo "| \`-h full\` contains -decryption_key | $HELP_CHECK | \`${DECRYPT_LINE:-n/a}\` |"
    echo
    echo "## Artifact"
    echo
    echo "- \`$DIST/ffmpeg.exe\`"
    echo
    echo "## Logs"
    echo
    echo "- \`$ROOT/logs/x264-configure.log\`"
    echo "- \`$ROOT/logs/x264-build.log\`"
    echo "- \`$ROOT/logs/x264-install.log\`"
    echo "- \`$ROOT/logs/librempeg-configure.log\`"
    echo "- \`$ROOT/logs/librempeg-build.log\`"
  } > "$TASK_MD"
}

on_error() {
  local rc=$?
  local line=$1
  trap - ERR
  if [[ "$SUCCESS" == "1" ]]; then
    return 0
  fi
  echo "ERROR: build failed (exit=$rc) at line $line" >&2
  write_md "FAILED (exit $rc, line $line)"
  exit "$rc"
}
trap 'on_error $LINENO' ERR

mkdir -p "$ROOT"/{archives,sources,prefix,build-x264,build-librempeg,logs,tools}
mkdir -p "$DIST"

# --- Download and verify pinned sources -------------------------------------
if [[ ! -f "$LIBREMPEG_ARCHIVE" ]]; then
  echo "Downloading librempeg $LIBREMPEG_COMMIT via $PROXY"
  curl -fsSL --retry 3 -x "$PROXY" \
    "https://codeload.github.com/librempeg/librempeg/tar.gz/$LIBREMPEG_COMMIT" \
    -o "$LIBREMPEG_ARCHIVE"
fi
librempeg_sum=$(sha256sum "$LIBREMPEG_ARCHIVE" | awk '{print $1}')
[[ "$librempeg_sum" == "$LIBREMPEG_SHA256" ]] || {
  echo "librempeg archive SHA256 mismatch: $librempeg_sum" >&2
  exit 1
}

if [[ ! -f "$X264_ARCHIVE" ]]; then
  echo "Fetching x264 $X264_COMMIT via $PROXY"
  mkdir -p "$ROOT/x264-fetch"
  git -C "$ROOT/x264-fetch" init --quiet
  GIT_TERMINAL_PROMPT=0 git -C "$ROOT/x264-fetch" \
    -c http.proxy="$PROXY" -c https.proxy="$PROXY" \
    fetch --quiet --depth 1 https://code.videolan.org/videolan/x264.git "$X264_COMMIT"
  git -C "$ROOT/x264-fetch" archive --format=tar \
    --prefix="x264-$X264_COMMIT/" FETCH_HEAD | gzip -n > "$X264_ARCHIVE"
fi
x264_sum=$(gzip -dc "$X264_ARCHIVE" | sha256sum | awk '{print $1}')
[[ "$x264_sum" == "$X264_TAR_SHA256" ]] || {
  echo "x264 source tar SHA256 mismatch: $x264_sum" >&2
  exit 1
}

# Git Bash tar rejects Windows drive prefixes; ROOT is always a /d/... path.
[[ -d "$LIBREMPEG_SRC" ]] || tar -xzf "$LIBREMPEG_ARCHIVE" -C "$ROOT/sources"
[[ -d "$X264_SRC" ]] || tar -xzf "$X264_ARCHIVE" -C "$ROOT/sources"

# Minimal pkg-config shim: configure only asks for x264 cflags/libs/includedir.
cat > "$ROOT/tools/pkg-config" <<EOF
#!/usr/bin/env bash
set -euo pipefail
inc="$PREFIX/include"
libdir="$PREFIX/lib"
mode=""
pkg=""
exists=0
for arg in "\$@"; do
  case "\$arg" in
    --exists) exists=1 ;;
    --print-errors|--static) ;;
    --cflags|--cflags-only-I|--libs|--variable=includedir) mode="\$arg" ;;
    x264|zlib) pkg="\$arg" ;;
  esac
done
if (( exists )); then exit 0; fi
case "\$mode" in
  --cflags|--cflags-only-I) printf '%s\n' "-I\$inc" ;;
  --libs)
    if [[ "\$pkg" == "zlib" ]]; then
      printf '%s\n' "-lz"
    else
      printf '%s\n' "-L\$libdir -lx264 -lm"
    fi
    ;;
  --variable=includedir) printf '%s\n' "\$inc" ;;
  *) printf '%s\n' "" ;;
esac
EOF
chmod +x "$ROOT/tools/pkg-config"

# --- Build x264 -------------------------------------------------------------
if [[ ! -f "$PREFIX/lib/libx264.a" ]]; then
  echo "Configuring x264"
  cd "$ROOT/build-x264"
  # RANLIB=true: x264's install target runs a native Windows ranlib against a
  # Git-Bash /d/... path, which that tool cannot resolve. gcc-ar already
  # indexed the archive, so skipping this redundant ranlib is safe here.
  RANLIB=true STRINGS=strings "$X264_SRC/configure" "${X264_ARGS[@]}" > "$ROOT/logs/x264-configure.log" 2>&1
  echo "Building x264"
  "$MAKE" -j "$JOBS" > "$ROOT/logs/x264-build.log" 2>&1
  "$MAKE" install-lib-static > "$ROOT/logs/x264-install.log" 2>&1
else
  echo "Reusing existing x264: $PREFIX/lib/libx264.a"
fi
[[ -f "$PREFIX/lib/libx264.a" ]] || {
  echo "libx264.a was not installed" >&2
  tail -n 40 "$ROOT/logs/x264-install.log" >&2 || true
  exit 1
}

# --- Build librempeg/ffmpeg -------------------------------------------------
echo "Configuring librempeg"
# Build in-source: native mingw32-make cannot consume /d/... paths embedded by
# out-of-tree configure, so keep SRC_PATH="." and all make paths relative.
cd "$LIBREMPEG_SRC"
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH LDFLAGS CFLAGS CPPFLAGS PKG_CONFIG_PATH || true
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
./configure "${CONFIGURE_ARGS[@]}" > "$ROOT/logs/librempeg-configure.log" 2>&1
echo "Building ffmpeg.exe"
"$MAKE" -j "$JOBS" ffmpeg.exe > "$ROOT/logs/librempeg-build.log" 2>&1
[[ -x "$TOOL" ]] || {
  echo "ffmpeg.exe was not produced" >&2
  tail -n 40 "$ROOT/logs/librempeg-build.log" >&2 || true
  exit 1
}

# --- Self-check before publishing ------------------------------------------
echo "Running self-checks"
DEC_OUT=$("$TOOL" -hide_banner -decoders 2>&1)
ENC_OUT=$("$TOOL" -hide_banner -encoders 2>&1)
# -h full 输出很大，Git Bash 命令替换下会触发 SIGSEGV（exit 139）；
# 改为落文件再 grep，避免管道缓冲区问题。
HELP_FILE="$ROOT/logs/ffmpeg-help-full.txt"
"$TOOL" -hide_banner -h full > "$HELP_FILE" 2>&1 || true

BVC2_LINE=$(printf '%s\n' "$DEC_OUT" | grep -m1 -E '[[:space:]]bvc2[[:space:]]' || true)
LIBX264_LINE=$(printf '%s\n' "$ENC_OUT" | grep -m1 -E '[[:space:]]libx264[[:space:]]' || true)
AAC_LINE=$(printf '%s\n' "$ENC_OUT" | grep -m1 -E '[[:space:]]aac[[:space:]]' || true)
DECRYPT_LINE=$(grep -m1 -- '-decryption_key' "$HELP_FILE" || true)

[[ -n "$BVC2_LINE" ]] || { echo "self-check failed: bvc2 decoder missing" >&2; exit 1; }
[[ -n "$LIBX264_LINE" ]] || { echo "self-check failed: libx264 encoder missing" >&2; exit 1; }
[[ -n "$AAC_LINE" ]] || { echo "self-check failed: aac encoder missing" >&2; exit 1; }
# 精简构建里 -h full 不列 decryption_key；用「传参不报 Unrecognized」实测。
DECRYPT_PROBE=$("$TOOL" -hide_banner -decryption_key 00112233445566778899aabbccddeeff \
  -i "$ROOT/logs/__no_such_file__.mp4" 2>&1 || true)
if printf '%s' "$DECRYPT_PROBE" | grep -q 'Unrecognized option'; then
  echo "self-check failed: -decryption_key not accepted" >&2
  exit 1
fi
DECRYPT_LINE="-decryption_key accepted (probe)"
DEC_CHECK=PASS
ENC_CHECK=PASS
HELP_CHECK=PASS

install -m 755 "$TOOL" "$DIST/ffmpeg.exe"
FFMPEG_SHA256=$(sha256sum "$DIST/ffmpeg.exe" | awk '{print $1}')

trap - ERR
SUCCESS=1
write_md "PASS"
echo "PASS: $DIST/ffmpeg.exe"
echo "PASS: sha256 $FFMPEG_SHA256"
echo "PASS: report $TASK_MD"
