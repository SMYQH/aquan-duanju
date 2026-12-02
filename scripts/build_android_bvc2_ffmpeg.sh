#!/usr/bin/env bash
# build_android_bvc2_ffmpeg.sh — 交叉编译安卓 bytevc2 转码专用 ffmpeg
#
# 与 build_android_ffmpeg.sh（投屏中继用，含网络/HLS）**严格分开**：
#   - 本脚本产物是精简构建：只有 file/pipe 协议、无网络栈、无 HLS muxer，
#     只带 bvc2/vvc/aac 解码器 + libx264/aac 编码器；
#   - 命名 libbvc2ffmpeg-<abi>.so，落位后是 libbvc2ffmpeg.so，
#     绝不覆盖中继用的 libffmpeg.so（findBytevc2FFmpeg 只认前者）。
#
# 源码：librempeg 主线（自带 ff_bvc2_decoder，无需补丁），版本钉死。
#
# 用法（MSYS2 bash）：
#   /d/msys64/usr/bin/bash scripts/build_android_bvc2_ffmpeg.sh
#   /d/msys64/usr/bin/bash scripts/build_android_bvc2_ffmpeg.sh arm64-v8a
set -euo pipefail

export PATH="/usr/bin:/bin:/mingw64/bin:$PATH"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$REPO_ROOT/build/bvc2-android"
SRC="$WORK/src"
BUILD="$WORK/build"
STAMPS="$WORK/stamps"
LOGS="$WORK/logs"
OUT="$REPO_ROOT/android/ffmpeg"
NDK="/d/Android/Sdk/ndk/28.2.13676358"
TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/windows-x86_64"
API=24

# ffmpeg configure 需要 host C 编译器编译 ffbuild 小工具（bin2c 等）。
# MSYS2 自带的 gcc 在部分环境不可用（会报 Host compiler lacks C11 support），
# 优先用 Windows bvc2 构建已验证的 /c/mingw64/bin/gcc。
HOST_CC=""
for cand in /c/mingw64/bin/gcc.exe /mingw64/bin/gcc.exe /usr/bin/gcc.exe; do
  if [ -x "$cand" ]; then HOST_CC="$cand"; break; fi
done
if [ -z "$HOST_CC" ]; then
  echo "no host C compiler found (need gcc for ffbuild tools)" >&2
  exit 1
fi
echo "[toolchain] host-cc=$HOST_CC"

PKG_CONFIG_BIN=/usr/bin/pkg-config
[ -x "$PKG_CONFIG_BIN" ] || PKG_CONFIG_BIN="$(which pkg-config 2>/dev/null || true)"
[ -n "$PKG_CONFIG_BIN" ] || { echo "pkg-config not found" >&2; exit 1; }

# 与 Windows bvc2 构建保持同一版本，便于对齐排障。
LIBREMPEG_COMMIT=3c6e03253f529ce4ff6c2c7740b4507cff29ffff
LIBREMPEG_SHA256=934d71c56018e8275c685f9eb3f818c988ea399e03fe67c35c9938a25f6b8e87
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
X264_SHA256_GZ=38d34b2799fa1cdba95cd79e212449dabde3631a5207b1402a1099d2c511164c
BVC2_TOOL_VERSION="bvc2-librempeg-android-1"

mkdir -p "$SRC" "$BUILD" "$STAMPS" "$LOGS" "$OUT"
cd "$WORK"

# Windows clang 的临时目录必须是正斜杠 Windows 路径（同 build_android_ffmpeg.sh）。
mkdir -p "$WORK/tmp"
BUILD_TMP_WIN=$(cygpath -m "$WORK/tmp")
export TMP="$BUILD_TMP_WIN" TEMP="$BUILD_TMP_WIN" TMPDIR="$BUILD_TMP_WIN"

# 源码获取：优先复用本地已下载的 Windows bvc2 构建源码（同版本、同 SHA），
# 只有本地没有时才联网（走 BVC2_PROXY，默认本机代理）。
PROXY="${BVC2_PROXY:-http://127.0.0.1:7890}"

fetch_sources() {
  local local_lr="$REPO_ROOT/build/bvc2-ffmpeg/work/sources/librempeg-$LIBREMPEG_COMMIT"
  if [ ! -d "$SRC/librempeg-$LIBREMPEG_COMMIT" ]; then
    if [ -d "$local_lr" ]; then
      echo "[fetch] reuse local librempeg $local_lr"
      cp -a "$local_lr" "$SRC/"
      # 本地目录是 Windows in-tree 构建过的：清掉 Windows 对象/配置，
      # 否则 Android make 会复用错架构的 .o 直接失败。
      (
        cd "$SRC/librempeg-$LIBREMPEG_COMMIT"
        make distclean >/dev/null 2>&1 || true
        find . -name '*.o' -delete 2>/dev/null || true
        find . -name '*.a' -delete 2>/dev/null || true
        # 只清 ffbuild 下的构建产物；ffbuild/common.mak 等是源码，
        # 整个删掉会让 make 报 "No rule to make target 'ffbuild/common.mak'"。
        rm -f config.h config.mak config.asm ffbuild/config.mak ffbuild/config.fate \
              ffbuild/config.log ffbuild/config.asm ffbuild/.config 2>/dev/null || true
      )
    else
      echo "[fetch] librempeg @$LIBREMPEG_COMMIT (proxy $PROXY)"
      local arc="$WORK/librempeg.tar.gz"
      [ -f "$arc" ] || curl -fsSL --retry 2 --max-time 1200 --proxy "$PROXY" \
        -o "$arc" \
        "https://codeload.github.com/librempeg/librempeg/tar.gz/$LIBREMPEG_COMMIT"
      python - "$arc" "$LIBREMPEG_SHA256" <<'PY'
import hashlib, pathlib, sys
got = hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest()
assert got == sys.argv[2], f"librempeg archive mismatch: {got}"
PY
      tar xzf "$arc" -C "$SRC"
    fi
  fi

  if [ ! -d "$SRC/x264-$X264_COMMIT" ]; then
    # Windows bvc2 构建的 x264 源码目录名是抽包后的名字，逐个探测。
    local cand
    for cand in \
      "$REPO_ROOT/build/bvc2-ffmpeg/work/sources/x264-$X264_COMMIT" \
      "$REPO_ROOT/build/ffmpeg-build/src/x264"; do
      if [ -d "$cand" ]; then
        echo "[fetch] reuse local x264 $cand"
        cp -a "$cand" "$SRC/x264-$X264_COMMIT"
        ( cd "$SRC/x264-$X264_COMMIT" && make distclean >/dev/null 2>&1 || true )
        find "$SRC/x264-$X264_COMMIT" -name '*.o' -delete 2>/dev/null || true
        find "$SRC/x264-$X264_COMMIT" -name '*.a' -delete 2>/dev/null || true
        break
      fi
    done
  fi
  if [ ! -d "$SRC/x264-$X264_COMMIT" ]; then
    echo "[fetch] x264 @$X264_COMMIT (proxy $PROXY)"
    local arc="$WORK/x264.tar.gz"
    [ -f "$arc" ] || curl -fsSL --retry 2 --max-time 1200 --proxy "$PROXY" \
      -o "$arc" "https://codeload.github.com/mirror/x264/tar.gz/$X264_COMMIT"
    python - "$arc" "$X264_SHA256_GZ" <<'PY'
import gzip, hashlib, pathlib, sys
got = hashlib.sha256(gzip.decompress(pathlib.Path(sys.argv[1]).read_bytes())).hexdigest()
assert got == sys.argv[2], f"x264 source mismatch: {got}"
PY
    tar xzf "$arc" -C "$SRC"
  fi
  echo "[fetch] done"
}

build_abi() {
  local abi="$1"
  local triple arch cpu x264_host
  case "$abi" in
    arm64-v8a)
      triple=aarch64-linux-android; arch=aarch64; cpu=armv8-a; x264_host=aarch64-linux ;;
    armeabi-v7a)
      triple=armv7a-linux-androideabi; arch=arm; cpu=armv7-a; x264_host=arm-linux ;;
    x86_64)
      triple=x86_64-linux-android; arch=x86_64; cpu=x86-64; x264_host=x86_64-linux ;;
    *) echo "unknown abi: $abi"; exit 1 ;;
  esac
  local PREFIX="$BUILD/prefix-$abi"
  local X264_PREFIX="$PREFIX/x264"
  local FFMPEG_SRC="$BUILD/librempeg-$abi"
  mkdir -p "$PREFIX"

  # ---- x264（静态 .a；禁 asm：交叉工具链的 asm 链最易踩坑） ----
  if [ ! -f "$STAMPS/$abi.x264" ]; then
    echo "[x264/$abi] configure + make"
    local x264_src="$BUILD/x264-$abi"
    rm -rf "$x264_src"; cp -a "$SRC/x264-$X264_COMMIT" "$x264_src"
    (
      cd "$x264_src"
      CC="$TOOLCHAIN/bin/clang.exe" \
      AR="$TOOLCHAIN/bin/llvm-ar" \
      STRIP="$TOOLCHAIN/bin/llvm-strip" \
      RANLIB="$TOOLCHAIN/bin/llvm-ranlib" \
      ./configure \
        --host="$x264_host" \
        --sysroot="$TOOLCHAIN/sysroot" \
        --enable-static --enable-pic --disable-cli --disable-asm \
        --prefix="$X264_PREFIX" \
        --extra-cflags="--target=${triple}${API} -Os" \
        --extra-ldflags="--target=${triple}${API}" \
        > "$LOGS/$abi.x264.configure.log" 2>&1
      make -j"$(nproc)" > "$LOGS/$abi.x264.make.log" 2>&1
      make install > "$LOGS/$abi.x264.install.log" 2>&1
    )
    touch "$STAMPS/$abi.x264"
    echo "[x264/$abi] OK"
  fi

  # ---- librempeg（in-tree：out-of-tree 会把绝对路径写进 Makefile，
  #      跨 ABI 复用同一源码目录会互相污染，故每 ABI 一份副本） ----
  if [ ! -f "$STAMPS/$abi.ffmpeg" ]; then
    echo "[ffmpeg/$abi] copy source + configure"
    rm -rf "$FFMPEG_SRC"; cp -a "$SRC/librempeg-$LIBREMPEG_COMMIT" "$FFMPEG_SRC"
    (
      cd "$FFMPEG_SRC"
      PKG_CONFIG_PATH="$X264_PREFIX/lib/pkgconfig" \
      ./configure \
        --target-os=android --enable-cross-compile \
        --arch="$arch" --cpu="$cpu" \
        --cc="$TOOLCHAIN/bin/clang.exe" \
        --host-cc="$HOST_CC" \
        --ar="$TOOLCHAIN/bin/llvm-ar" --nm="$TOOLCHAIN/bin/llvm-nm" \
        --ranlib="$TOOLCHAIN/bin/llvm-ranlib" --strip="$TOOLCHAIN/bin/llvm-strip" \
        --sysroot="$TOOLCHAIN/sysroot" \
        --pkg-config="$PKG_CONFIG_BIN" --pkg-config-flags=--static \
        --disable-everything --disable-autodetect --disable-shared --enable-static \
        --disable-doc --disable-debug --disable-ffplay --disable-ffprobe --disable-network \
        --enable-ffmpeg --enable-pthreads \
        --enable-protocol=file,pipe --enable-demuxer=mov --enable-muxer=mp4,null \
        --enable-decoder=bvc2,vvc,aac --enable-parser=aac \
        --enable-encoder=libx264,aac \
        --enable-filter=scale,format,aformat,null,anull \
        --enable-agpl --enable-gpl --enable-version3 --enable-libx264 \
        --extra-cflags="--target=${triple}${API} -Os -fPIE -I$X264_PREFIX/include" \
        --extra-ldflags="--target=${triple}${API} -L$X264_PREFIX/lib -pie -s" \
        > "$LOGS/$abi.ffmpeg.configure.log" 2>&1
      echo "[ffmpeg/$abi] make"
      make -j"$(nproc)" ffmpeg > "$LOGS/$abi.ffmpeg.make.log" 2>&1
    )
    touch "$STAMPS/$abi.ffmpeg"
    echo "[ffmpeg/$abi] OK"
  fi

  # ---- 自检 + 落位 ----
  local TOOL="$FFMPEG_SRC/ffmpeg"
  [ -f "$TOOL" ] || { echo "[$abi] ffmpeg not produced" >&2; tail -30 "$LOGS/$abi.ffmpeg.make.log" >&2; exit 1; }
  # Android ELF 不能在 Windows host 上执行，改用静态字符串检查能力标志。
  local STRS="$TOOLCHAIN/bin/llvm-strings.exe"
  [ -x "$STRS" ] || STRS="$TOOLCHAIN/bin/llvm-strings"
  [ -x "$STRS" ] || STRS=strings
  # 注意：不能用 `printf | grep -q` —— grep -q 提前退出会触发 SIGPIPE，
  # 在 `set -o pipefail` 下整条管道被判失败（误报 missing）。落文件再查。
  local flagfile="$LOGS/$abi.strings.txt"
  "$STRS" "$TOOL" 2>/dev/null > "$flagfile"
  grep -qE '^bvc2$' "$flagfile" \
    || { echo "[$abi] self-check failed: bvc2 missing" >&2; exit 1; }
  grep -q 'libx264' "$flagfile" \
    || { echo "[$abi] self-check failed: libx264 missing" >&2; exit 1; }
  grep -q 'decryption_key' "$flagfile" \
    || { echo "[$abi] self-check failed: decryption_key missing" >&2; exit 1; }

  local out="$OUT/libbvc2ffmpeg-$abi.so"
  "$TOOLCHAIN/bin/llvm-strip" -o "$out" "$TOOL"
  echo "[out/$abi] $out ($(stat -c %s "$out" 2>/dev/null || wc -c < "$out") bytes)"
}

fetch_sources

ABIS=(arm64-v8a armeabi-v7a x86_64)
if [ $# -gt 0 ]; then ABIS=("$@"); fi
for abi in "${ABIS[@]}"; do
  build_abi "$abi"
done

echo "=== SHA256（登记 android/ffmpeg/README.md 用） ==="
sha256sum "$OUT"/libbvc2ffmpeg-*.so 2>/dev/null || true
echo "TOOL_VERSION=$BVC2_TOOL_VERSION"
echo "ALL_DONE"
