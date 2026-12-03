#!/usr/bin/env bash
# build_bvc2_ffmpeg_unix.sh — 在 Linux / macOS 上原生构建 bytevc2 转码专用 ffmpeg
#
# 用途：红果部分分集只下发 bytevc2（字节自研编码），开源 mpv 内核无解码器，
# 需用带 bvc2 解码器的 ffmpeg 解密并转 H.264/AAC。
#
# **为什么不交叉编译**：macOS 二进制需要 Mach-O 链接器与 Objective-C 运行时，
# 在 Linux/Windows 上无法产出；因此本脚本在目标平台原生运行，由 CI 的
# linux / macos job 分别调用。
#
# 产物：build/bvc2-ffmpeg/<arch>/ffmpeg
#   build_linux.py / build_macos.py 会把它拷进发布产物并改名为 bvc2-ffmpeg
#   （与投屏中继用的 ffmpeg 严格分开——中继需要网络栈与 HLS muxer）。
#
# 用法：
#   bash scripts/build_bvc2_ffmpeg_unix.sh linux-x64
#   bash scripts/build_bvc2_ffmpeg_unix.sh macos-arm64
set -euo pipefail

TARGET="${1:-}"
case "$TARGET" in
  linux-x64)   ARCH_DIR="x64";   HOST_TRIPLE="x86_64-linux-gnu" ;;
  macos-arm64) ARCH_DIR="arm64"; HOST_TRIPLE="aarch64-apple-darwin" ;;
  *) echo "usage: $0 <linux-x64|macos-arm64>" >&2; exit 1 ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$REPO_ROOT/build/bvc2-unix"
SRC="$WORK/src"
BUILD="$WORK/build"
PREFIX="$BUILD/prefix"
LOGS="$WORK/logs"
OUT="$REPO_ROOT/build/bvc2-ffmpeg/$ARCH_DIR"

# 与桌面/Android 保持同一版本，便于对齐排障。
LIBREMPEG_COMMIT=3c6e03253f529ce4ff6c2c7740b4507cff29ffff
LIBREMPEG_SHA256=934d71c56018e8275c685f9eb3f818c988ea399e03fe67c35c9938a25f6b8e87
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
# x264 的这个哈希是 **gzip 解压后 tar 内容** 的 sha256（不是压缩包的）。
# 本地与 CI 实测一致（codeload.github.com/mirror/x264 同 commit）。
X264_SHA256_TAR=df62afece4eecef8ddf196f115dfec6e936a21b04ec2117a0f4e412de29b20e5

JOBS="$( (command -v nproc >/dev/null && nproc) || sysctl -n hw.ncpu || echo 4)"

# 跨平台 sha256：macOS 没有 sha256sum（只有 shasum -a 256），统一走 python3。
sha256_file() {
  python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}
sha256_gzip() {
  python3 -c 'import gzip,hashlib,sys;print(hashlib.sha256(gzip.open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

mkdir -p "$SRC" "$BUILD" "$LOGS" "$OUT"
cd "$WORK"

fetch_sources() {
  if [ ! -d "$SRC/librempeg-$LIBREMPEG_COMMIT" ]; then
    echo "[fetch] librempeg @$LIBREMPEG_COMMIT"
    local arc="$WORK/librempeg.tar.gz"
    [ -f "$arc" ] || curl -fsSL --retry 3 --max-time 900 \
      -o "$arc" "https://codeload.github.com/librempeg/librempeg/tar.gz/$LIBREMPEG_COMMIT"
    local got
    got="$(sha256_file "$arc")"
    [ "$got" = "$LIBREMPEG_SHA256" ] || { echo "librempeg archive mismatch: $got" >&2; exit 1; }
    tar xzf "$arc" -C "$SRC"
  fi
  if [ ! -d "$SRC/x264-$X264_COMMIT" ]; then
    echo "[fetch] x264 @$X264_COMMIT"
    local arc="$WORK/x264.tar.gz"
    [ -f "$arc" ] || curl -fsSL --retry 3 --max-time 900 \
      -o "$arc" "https://codeload.github.com/mirror/x264/tar.gz/$X264_COMMIT"
    local got
    got="$(sha256_gzip "$arc")"
    [ "$got" = "$X264_SHA256_TAR" ] || { echo "x264 source mismatch: $got" >&2; exit 1; }
    tar xzf "$arc" -C "$SRC"
  fi
  echo "[fetch] done"
}

# 平台相关的 configure 参数。
platform_args() {
  case "$TARGET" in
    linux-x64)
      X264_ARGS=(--host="$HOST_TRIPLE" --disable-asm)
      MEDIA_ARGS=(--arch=x86_64 --target-os=linux --enable-cross-compile
                 --extra-cflags="-I../prefix/include" --extra-ldflags="-L../prefix/lib")
      THREAD_ARGS=(--enable-pthreads)
      ;;
    macos-arm64)
      export SDKROOT
      SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
      export MACOSX_DEPLOYMENT_TARGET=13.0
      X264_ARGS=(--host="$HOST_TRIPLE"
                 --extra-cflags="-arch arm64 -mmacosx-version-min=13.0"
                 --extra-ldflags="-arch arm64 -mmacosx-version-min=13.0"
                 --disable-asm)
      MEDIA_ARGS=(--arch=aarch64 --target-os=darwin --cc=/usr/bin/clang
                 --extra-cflags="-arch arm64 -mmacosx-version-min=13.0 -I../prefix/include"
                 --extra-ldflags="-arch arm64 -mmacosx-version-min=13.0 -L../prefix/lib")
      THREAD_ARGS=(--enable-pthreads)
      ;;
  esac
}

fetch_sources
platform_args

# 环境自检：缺工具时一次性看清（configure 内部报 command not found 很难排查）。
echo "[env] cc=$(command -v cc || echo MISSING) gcc=$(command -v gcc || echo MISSING) make=$(command -v make || echo MISSING) python3=$(command -v python3 || echo MISSING) pkg-config=$(command -v pkg-config || echo MISSING) nasm=$(command -v nasm || echo -) yasm=$(command -v yasm || echo -)"
case "$TARGET" in
  linux-x64) echo "[env] host-gcc=$(command -v x86_64-linux-gnu-gcc || echo MISSING)" ;;
  macos-arm64) echo "[env] xcrun=$(command -v xcrun || echo MISSING) clang=$(command -v clang || echo MISSING)" ;;
esac

# ---- x264（静态 .a） ----
if [ ! -f "$PREFIX/lib/libx264.a" ]; then
  echo "[x264] configure + make"
  rm -rf "$BUILD/x264"; mkdir -p "$BUILD/x264"; cd "$BUILD/x264"
  if ! "../sources/x264-$X264_COMMIT/configure" --prefix=../prefix "${X264_ARGS[@]}" \
    --enable-static --enable-pic --disable-cli --disable-opencl --disable-avs \
    --disable-swscale --disable-lavf --disable-ffms --disable-gpac --disable-lsmash \
    --disable-bashcompletion > "$LOGS/x264-configure.log" 2>&1; then
    echo "x264 configure failed:" >&2; tail -30 "$LOGS/x264-configure.log" >&2; exit 1
  fi
  if ! make -j"$JOBS" > "$LOGS/x264-make.log" 2>&1; then
    echo "x264 make failed:" >&2; tail -30 "$LOGS/x264-make.log" >&2; exit 1
  fi
  if ! make install-lib-static > "$LOGS/x264-install.log" 2>&1; then
    echo "x264 install failed:" >&2; tail -30 "$LOGS/x264-install.log" >&2; exit 1
  fi
  cd "$WORK"
fi
echo "[x264] OK"

# ---- librempeg（精简：只有 file/pipe，无网络栈、无 HLS muxer） ----
echo "[librempeg] configure + make"
rm -rf "$BUILD/librempeg"; mkdir -p "$BUILD/librempeg"; cd "$BUILD/librempeg"
export PKG_CONFIG_PATH=
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH LDFLAGS CFLAGS CPPFLAGS || true
"../sources/librempeg-$LIBREMPEG_COMMIT/configure" --prefix=../prefix "${MEDIA_ARGS[@]}" \
  --disable-everything --disable-autodetect --disable-shared --enable-static \
  --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --disable-network \
  --enable-ffmpeg "${THREAD_ARGS[@]}" \
  --enable-protocol=file,pipe --enable-demuxer=mov --enable-muxer=mp4,null \
  --enable-decoder=bvc2,vvc,aac --enable-parser=aac \
  --enable-encoder=libx264,aac \
  --enable-filter=scale,format,aformat,null,anull \
  --enable-agpl --enable-gpl --enable-version3 --enable-libx264 \
  --disable-asm \
  --pkg-config-flags=--static \
  > "$LOGS/librempeg-configure.log" 2>&1 || {
    echo "librempeg configure failed:" >&2; tail -30 "$LOGS/librempeg-configure.log" >&2; exit 1; }
if ! make -j"$JOBS" ffmpeg > "$LOGS/librempeg-make.log" 2>&1; then
  echo "librempeg make failed:" >&2; tail -30 "$LOGS/librempeg-make.log" >&2; exit 1
fi
cd "$WORK"

TOOL="$BUILD/librempeg/ffmpeg"
[ -x "$TOOL" ] || { echo "ffmpeg not produced" >&2; tail -40 "$LOGS/librempeg-make.log" >&2; exit 1; }

# ---- 自检（本平台二进制可直接执行） ----
"$TOOL" -hide_banner -decoders 2>&1 | grep -qE '[[:space:]]bvc2[[:space:]]' \
  || { echo "self-check failed: bvc2 decoder missing" >&2; exit 1; }
"$TOOL" -hide_banner -encoders 2>&1 | grep -qE '[[:space:]]libx264[[:space:]]' \
  || { echo "self-check failed: libx264 encoder missing" >&2; exit 1; }
"$TOOL" -hide_banner -encoders 2>&1 | grep -qE '[[:space:]]aac[[:space:]]' \
  || { echo "self-check failed: aac encoder missing" >&2; exit 1; }
"$TOOL" -hide_banner -decryption_key 00112233445566778899aabbccddeeff -i /nonexistent.mp4 2>&1 \
  | grep -q 'Unrecognized option' \
  && { echo "self-check failed: -decryption_key not accepted" >&2; exit 1; }

mkdir -p "$OUT"
install -m 755 "$TOOL" "$OUT/ffmpeg"
echo "[out] $OUT/ffmpeg ($(stat -c %s "$OUT/ffmpeg" 2>/dev/null || wc -c < "$OUT/ffmpeg") bytes)"
sha256sum "$OUT/ffmpeg"
echo "ALL_DONE"
