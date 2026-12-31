#!/usr/bin/env bash
# ============================================================================
# 构建 nyanmisaka/ffmpeg-rockchip (aarch64) —— 产出 ffmpeg 与 ffprobe
#
# 两种产物档位（BUILD_PROFILE）：
#   full    （默认）通用完整版：rkmpp/rkrga 硬解硬转 + x264/x265/xvid/vpx/aom/
#           svtav1/dav1d/webp/zimg/openjpeg/opus/vorbis/mp3lame/srt/openssl/
#           字体文本（freetype/fontconfig/fribidi/libass）等，全部静态链接
#   minimal 精简版：仅 rkmpp + rkrga + libdrm（硬件解码/缩放最小依赖）
#
# 典型硬件解码管线：
#   ffmpeg -hide_banner -loglevel error -hwaccel rkmpp -hwaccel_output_format drm_prime \
#          -rtsp_transport tcp -i <rtsp-url> -an \
#          -vf "fps=N,scale_rkrga=640:360:format=bgr24,hwdownload,format=bgr24" \
#          -f rawvideo -pix_fmt bgr24 -
#
# 静态链接策略：
#   - MPP / RGA 用 nyanmisaka fork 从源码静态编译；
#   - Debian 提供的 -dev 包只取 .a 归档（不取 .so），脚本逐个校验
#     pkg-config --libs --static 里每个 -l 都有对应 .a，缺一个就放弃该库
#     （写入 BUILD_INFO 的 skipped 列表），不会中途 configure 失败；
#   - Debian 缺少 .a / .pc 的库（dav1d、SVT-AV1、harfbuzz、libunibreak）在
#     full 档位从源码静态编译补齐；
#   - 打包阶段用 ldd 审计：除 glibc/libgcc_s 外不得有任何动态依赖。
#
# 环境变量：
#   FFMPEG_BRANCH       ffmpeg-rockchip 分支（默认 9.1，当前最新）
#   BUILD_PROFILE       full（默认）| minimal
#   MPP_COMMIT / RGA_COMMIT / DAV1D_TAG / SVTAV1_TAG / HARFBUZZ_TAG / LIBUNIBREAK_TAG
# ============================================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${ROOT}/.build"
PREFIX="${BUILD}/prefix"
SRC="${BUILD}/src"
DIST="${ROOT}/dist"

mkdir -p "$BUILD" "$DIST"
# 全量输出同时落盘，CI 失败时由 workflow 发布为 build-failure.log 便于离线排查
exec > >(tee "${BUILD}/build.log") 2>&1
trap 'echo "[trap] FAILED line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

FFMPEG_BRANCH="${FFMPEG_BRANCH:-9.1}"
BUILD_PROFILE="${BUILD_PROFILE:-full}"
MPP_REPO="https://github.com/nyanmisaka/mpp.git"
MPP_BRANCH="jellyfin-mpp"
MPP_COMMIT="${MPP_COMMIT:-848b885f95587994a53216e435f650041a894e31}"
RGA_REPO="https://github.com/nyanmisaka/rk-mirrors.git"
RGA_BRANCH="jellyfin-rga"
RGA_COMMIT="${RGA_COMMIT:-1d330cc28551943bed3380261a5a9c6fbd58ff53}"
FFMPEG_REPO="https://github.com/nyanmisaka/ffmpeg-rockchip.git"
DAV1D_TAG="${DAV1D_TAG:-1.6.0}"
SVTAV1_TAG="${SVTAV1_TAG:-v4.3.1}"
HARFBUZZ_TAG="${HARFBUZZ_TAG:-15.2.0}"
LIBUNIBREAK_TAG="${LIBUNIBREAK_TAG:-libunibreak_8_0_1}"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[warn] %s\n' "$*" >&2; }

mkdir -p "$BUILD" "$SRC" "$PREFIX/lib" "$PREFIX/include" "$DIST"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}"

# 浅拉取到指定 ref（SHA 或分支名），返回实际 HEAD commit
checkout_pinned() { # $1 repo  $2 dir  $3 ref  $4 fallback_branch
  local repo="$1" dir="$2" ref="$3" fallback="$4"
  if [ ! -d "$dir/.git" ]; then
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" remote add origin "$repo"
  fi
  if ! git -C "$dir" fetch -q --depth 1 origin "$ref" 2>/dev/null; then
    git -C "$dir" fetch -q --depth 1 origin "$fallback"
  fi
  if git -C "$dir" cat-file -e "${ref}^{commit}" 2>/dev/null; then
    git -C "$dir" checkout -q --detach "$ref"
  else
    git -C "$dir" checkout -q --detach FETCH_HEAD
  fi
  git -C "$dir" rev-parse HEAD
}

fetch_tarball() { # $1 owner/repo  $2 tag  $3 dirname
  # 注意：`local a=.. b=${a}` 会先展开全部词再赋值，${a} 此时未定义（set -u 直接报错），
  # 必须分行声明。
  local repo="$1" tag="$2" name="$3"
  local tgz="${SRC}/${name}__${tag}.tar.gz"
  if [ ! -d "${SRC}/${name}" ]; then
    [ -f "$tgz" ] || curl -fsSL --retry 3 -o "$tgz" \
      "https://codeload.github.com/${repo}/tar.gz/refs/tags/${tag}"
    rm -rf "${SRC:?}/${name}"
    mkdir -p "${SRC}/${name}"
    tar -xzf "$tgz" -C "${SRC}/${name}" --strip-components=1
  fi
}

# ---------------------------------------------------------------------------
# 1) MPP（静态 librockchip_mpp.a）
# ---------------------------------------------------------------------------
log "MPP: nyanmisaka/mpp ${MPP_BRANCH} @ ${MPP_COMMIT}"
MPP_DIR="${BUILD}/mpp"
MPP_REV="$(checkout_pinned "$MPP_REPO" "$MPP_DIR" "$MPP_COMMIT" "$MPP_BRANCH")"
if [ ! -f "${PREFIX}/lib/librockchip_mpp.a" ]; then
  cmake -S "$MPP_DIR" -B "${MPP_DIR}/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_TEST=OFF \
    -DBUILD_SHARED_LIBS=OFF
  cmake --build "${MPP_DIR}/build" -j"$(nproc)"
  cmake --install "${MPP_DIR}/build"
  rm -f "${PREFIX}"/lib/librockchip_mpp.so*
else
  log "MPP: prefix exists, skip build"
fi

# ---------------------------------------------------------------------------
# 2) RGA（静态 librga.a）
# ---------------------------------------------------------------------------
log "RGA: nyanmisaka/rk-mirrors ${RGA_BRANCH} @ ${RGA_COMMIT}"
RGA_DIR="${BUILD}/rga"
RGA_REV="$(checkout_pinned "$RGA_REPO" "$RGA_DIR" "$RGA_COMMIT" "$RGA_BRANCH")"
if [ ! -f "${PREFIX}/lib/librga.a" ]; then
  # jellyfin-rga 的 meson.build 写死 shared_library()，无视 --default-library=static，
  # 与上游 Rockchip-FFmpeg-Builds 的 50-rkrga.sh 一样改为 library() 以产出 .a
  sed -i 's/shared_library/library/g' "${RGA_DIR}/meson.build"
  meson setup "${RGA_DIR}/build" "$RGA_DIR" \
    --prefix="$PREFIX" \
    --libdir=lib \
    --buildtype=release \
    --default-library=static \
    -Dcpp_args=-fpermissive \
    -Dlibdrm=false \
    -Dlibrga_demo=false
  ninja -C "${RGA_DIR}/build" install
else
  log "RGA: prefix exists, skip build"
fi

# ---------------------------------------------------------------------------
# 3) 源码补齐 Debian 没有静态归档的库（仅 full 档位；失败自动降级跳过）
# ---------------------------------------------------------------------------
if [ "$BUILD_PROFILE" = "full" ]; then

  # 3a) dav1d（AV1 解码器；Debian libdav1d-dev 无 libdav1d.a）
  if [ ! -f "${PREFIX}/lib/libdav1d.a" ]; then
    log "dav1d ${DAV1D_TAG} (source build, static)"
    if ( set -euo pipefail
      fetch_tarball videolan/dav1d "$DAV1D_TAG" dav1d
      rm -rf "${SRC}/dav1d/build"
      meson setup "${SRC}/dav1d/build" "${SRC}/dav1d" \
        --prefix="$PREFIX" --libdir=lib --buildtype=release \
        --default-library=static \
        -Denable_tools=false -Denable_tests=false -Denable_examples=false -Denable_docs=false
      ninja -C "${SRC}/dav1d/build" install
    ); then
      log "dav1d: ok"
    else
      warn "dav1d: build failed, continue without libdav1d"
    fi
  else
    log "dav1d: prefix exists, skip build"
  fi

  # 3b) SVT-AV1（AV1 编码器；Debian libsvtav1-dev 无静态归档；失败仍可由 libaom 兜底）
  if [ ! -f "${PREFIX}/lib/libSvtAv1Enc.a" ]; then
    log "SVT-AV1 ${SVTAV1_TAG} (source build, static)"
    if ( set -euo pipefail
      fetch_tarball AOMediaCodec/SVT-AV1 "$SVTAV1_TAG" svtav1
      rm -rf "${SRC}/svtav1/build"
      cmake -S "${SRC}/svtav1" -B "${SRC}/svtav1/build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_TESTING=OFF
      cmake --build "${SRC}/svtav1/build" -j"$(nproc)"
      cmake --install "${SRC}/svtav1/build"
    ); then
      log "SVT-AV1: ok"
    else
      warn "SVT-AV1: build failed, continue without libsvtav1"
    fi
  else
    log "SVT-AV1: prefix exists, skip build"
  fi

  # 3c) libunibreak（libass 的静态依赖；Debian libunibreak-dev 无 .a，源码仅十几个 .c）
  if [ ! -f "${PREFIX}/lib/libunibreak.a" ]; then
    log "libunibreak ${LIBUNIBREAK_TAG} (source build, static)"
    if ( set -euo pipefail
      fetch_tarball adah1972/libunibreak "$LIBUNIBREAK_TAG" libunibreak
      cd "${SRC}/libunibreak"
      rm -rf obj && mkdir -p obj
      # 源文件清单与上游 src/Makefile.am 的 libunibreak_la_SOURCES 一致。
      # 不能 glob src/*.c：eastasianwidthdata.c / emojidata.c / *_data.c 是
      # 替代数据变体，与 def 版重复定义同一符号（ub_is_op_east_asian 等），
      # 静态链接时报 multiple definition。
      for f in unibreakbase unibreakdef linebreak linebreakdata linebreakdef \
               eastasianwidthdef emojidef graphemebreak wordbreak; do
        gcc -O2 -fPIC -Isrc -c "src/${f}.c" -o "obj/${f}.o"
      done
      ar rcs "${PREFIX}/lib/libunibreak.a" obj/*.o
      install -m 644 src/*.h "${PREFIX}/include/"
      mkdir -p "${PREFIX}/lib/pkgconfig"
      ver="${LIBUNIBREAK_TAG#libunibreak_}"
      ver="${ver//_/.}"
      cat > "${PREFIX}/lib/pkgconfig/libunibreak.pc" <<PC
prefix=${PREFIX}
libdir=${PREFIX}/lib
includedir=${PREFIX}/include

Name: libunibreak
Description: Unicode line/word/grapheme breaking library
Version: ${ver}
Libs: -L\${libdir} -lunibreak
Cflags: -I\${includedir}
PC
    ); then
      log "libunibreak: ok"
    else
      warn "libunibreak: build failed, continue without libunibreak"
    fi
  else
    log "libunibreak: prefix exists, skip build"
  fi

  # 3d) harfbuzz（libass 的静态依赖；Debian libharfbuzz-dev 无 .a）
  if [ ! -f "${PREFIX}/lib/libharfbuzz.a" ]; then
    log "harfbuzz ${HARFBUZZ_TAG} (source build, static)"
    if ( set -euo pipefail
      fetch_tarball harfbuzz/harfbuzz "$HARFBUZZ_TAG" harfbuzz
      rm -rf "${SRC}/harfbuzz/build"
      meson setup "${SRC}/harfbuzz/build" "${SRC}/harfbuzz" \
        --prefix="$PREFIX" --libdir=lib --buildtype=release \
        --default-library=static \
        -Dfreetype=enabled \
        -Dglib=disabled -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled \
        -Dicu=disabled -Dgraphite2=disabled \
        -Dtests=disabled -Ddocs=disabled -Dutilities=disabled \
        -Dintrospection=disabled -Dbenchmark=disabled
      ninja -C "${SRC}/harfbuzz/build" install
    ); then
      log "harfbuzz: ok"
    else
      warn "harfbuzz: build failed, continue without libharfbuzz (libass 将被跳过)"
    fi
  else
    log "harfbuzz: prefix exists, skip build"
  fi

fi

# ---------------------------------------------------------------------------
# 4) 探测可静态链接的 Debian 库，收集 .a 到 PREFIX/lib，生成 --enable-* 列表
# ---------------------------------------------------------------------------
log "detect statically linkable libraries"
ALLOW_SYSTEM_LIBS=" c m dl pthread rt resolv util gcc gcc_s stdc++ atomic crypt "
ENABLE_FLAGS=()
ENABLED_LIBS=()
SKIPPED_LIBS=()

find_static_archive() { # $1 = 库名（不含 lib 前缀与 .a 后缀），输出归档绝对路径
  local name="$1" p
  if [ -f "${PREFIX}/lib/lib${name}.a" ]; then
    echo "${PREFIX}/lib/lib${name}.a"
    return 0
  fi
  p="$(gcc -print-file-name="lib${name}.a" 2>/dev/null || true)"
  if [ -n "$p" ] && [ -f "$p" ]; then
    echo "$p"
    return 0
  fi
  return 1
}

try_enable_pc() { # $1 = ffmpeg 开关名（--enable-<flag>）  $2 = pkg-config 模块名
  local flag="$1" module="$2" out lib p
  if ! pkg-config --exists "$module" 2>/dev/null; then
    SKIPPED_LIBS+=("${flag} (missing module ${module})")
    return 1
  fi
  if ! out="$(pkg-config --libs --static "$module" 2>/dev/null)"; then
    SKIPPED_LIBS+=("${flag} (static dependency of ${module} unresolved)")
    return 1
  fi
  # 第一遍：校验所有 -l 均有静态归档
  for lib in $(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^-l//p'); do
    case "$ALLOW_SYSTEM_LIBS" in *" ${lib} "*) continue ;; esac
    if ! find_static_archive "$lib" >/dev/null; then
      SKIPPED_LIBS+=("${flag} (missing lib${lib}.a, needed by ${module})")
      return 1
    fi
  done
  # 第二遍：把 Debian 系统路径里的 .a 复制进 PREFIX/lib，让链接器优先选 .a 而非 .so
  for lib in $(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^-l//p'); do
    case "$ALLOW_SYSTEM_LIBS" in *" ${lib} "*) continue ;; esac
    p="$(find_static_archive "$lib")"
    case "$p" in
      "${PREFIX}/lib/"*) ;;
      *) cp -n "$p" "${PREFIX}/lib/" ;;
    esac
  done
  ENABLE_FLAGS+=("--enable-${flag}")
  ENABLED_LIBS+=("${flag}")
}

# libdrm 是 drm_prime 硬件帧上下文的硬依赖，必须有
if ! try_enable_pc libdrm libdrm; then
  echo "ERROR: static libdrm not available" >&2
  exit 1
fi

if [ "$BUILD_PROFILE" = "full" ]; then
  PC_LIBS=(
    "libx264 x264"
    "libx265 x265"
    "libvpx vpx"
    "libaom aom"
    "libwebp libwebp"
    "libzimg zimg"
    "libopenjpeg libopenjp2"
    "libopus opus"
    "libvorbis vorbis"
    "libmp3lame lame"
    "libass libass"
    "libharfbuzz harfbuzz"
    "libfreetype freetype2"
    "libfontconfig fontconfig"
    "libfribidi fribidi"
    "libsrt srt"
    "libdav1d dav1d"
    "libsvtav1 SvtAv1Enc"
    "openssl openssl"
    "zlib zlib"
    "bzlib bzip2"
    "lzma liblzma"
  )
  for pair in "${PC_LIBS[@]}"; do
    # shellcheck disable=SC2086
    try_enable_pc $pair || true
  done

  # libxvidcore 没有 pkg-config，单独探测（头文件 + 静态归档）
  if [ -f /usr/include/xvid.h ] && p="$(find_static_archive xvidcore)"; then
    case "$p" in
      "${PREFIX}/lib/"*) ;;
      *) cp -n "$p" "${PREFIX}/lib/" ;;
    esac
    ENABLE_FLAGS+=("--enable-libxvid")
    ENABLED_LIBS+=("libxvid")
  else
    SKIPPED_LIBS+=("libxvid (missing xvid.h or libxvidcore.a)")
  fi
fi

log "enabled: ${ENABLED_LIBS[*]:-(none)}"
log "skipped: ${SKIPPED_LIBS[*]:-(none)}"

# ---------------------------------------------------------------------------
# 4b) 把系统 libdir 下的全部静态归档收进 PREFIX/lib
# ---------------------------------------------------------------------------
# ffmpeg 除了探测我们列出的模块外，还会按组件依赖再查一些「附属模块」，
# 例如 --enable-libvorbis 需要 libvorbisenc.pc（-lvorbisenc），libwebp 动画编码
# 需要 -lwebpmux。若这些归档不在 PREFIX/lib，链接器会退而取系统的 .so，
# 并把 libvorbis.so.0 / libogg.so.0 / libwebp.so.7 等拖进动态依赖。
# 统一预置全部 .a 后，任何 -l 都能在 -L$PREFIX/lib 命中静态归档。
# 但 glibc 自身的静态归档必须排除：隐式 -lc / -lm 会命中 prefix 里的 libc.a /
# libm.a，configure 的首次 C 编译器测试就失败（且静态 libc 与动态 crt 不兼容）。
log "stage system static archives -> ${PREFIX}/lib"
is_glibc_archive() {
  case "$1" in
    libc.a|libc_nonshared.a|libm.a|libmvec.a|libpthread.a|libpthread_nonshared.a|\
    libdl.a|librt.a|libresolv.a|libutil.a|libanl.a|libcrypt.a|libBrokenLocale.a|\
    libnss_*.a|libthread_db.a|libmcheck.a) return 0 ;;
    *) return 1 ;;
  esac
}
for d in /usr/lib/aarch64-linux-gnu /usr/lib; do
  [ -d "$d" ] || continue
  for f in "$d"/lib*.a; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    is_glibc_archive "$base" && continue
    cp -n "$f" "${PREFIX}/lib/"
  done
done
ls "${PREFIX}/lib" | grep -c '\.a$' | sed 's/^/static archives in prefix: /'


# ---------------------------------------------------------------------------
# 5) FFmpeg（ffmpeg-rockchip）
# ---------------------------------------------------------------------------
log "FFmpeg: nyanmisaka/ffmpeg-rockchip ${FFMPEG_BRANCH} (profile=${BUILD_PROFILE})"
FF_DIR="${BUILD}/ffmpeg"
FF_REV="$(checkout_pinned "$FFMPEG_REPO" "$FF_DIR" "$FFMPEG_BRANCH" "$FFMPEG_BRANCH")"

cd "$FF_DIR"
make distclean >/dev/null 2>&1 || true
if ! ./configure \
  --prefix="$PREFIX" \
  --arch=aarch64 \
  --target-os=linux \
  --pkg-config-flags="--static" \
  --enable-gpl \
  --enable-version3 \
  --enable-rkmpp \
  --enable-rkrga \
  "${ENABLE_FLAGS[@]}" \
  --disable-autodetect \
  --disable-debug \
  --disable-doc \
  --disable-ffplay \
  --extra-cflags="-I${PREFIX}/include" \
  --extra-ldflags="-L${PREFIX}/lib -static-libstdc++" \
  --extra-libs="-lstdc++ -lm -ldl -lpthread"; then
  log "configure failed: dumping diagnostics"
  echo "--- pkg-config --cflags --libs --static libass ---" >&2
  pkg-config --cflags --libs --static libass >&2 || true
  echo "--- tail of ffbuild/config.log ---" >&2
  tail -n 120 ffbuild/config.log >&2 || true
  exit 1
fi

make -j"$(nproc)"

# ---------------------------------------------------------------------------
# 6) 打包
# ---------------------------------------------------------------------------
log "package -> ${DIST}"
rm -f "${DIST}/ffmpeg" "${DIST}/ffprobe" "${DIST}/SHA256SUMS" "${DIST}/BUILD_INFO.txt"
cp -f "${FF_DIR}/ffmpeg" "${FF_DIR}/ffprobe" "$DIST/"
strip --strip-unneeded "${DIST}/ffmpeg" "${DIST}/ffprobe" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 7) 自检
# ---------------------------------------------------------------------------
log "self-check"
FF="${DIST}/ffmpeg"
FP="${DIST}/ffprobe"

fail() { echo "SELF-CHECK FAILED: $*" >&2; exit 1; }

# 7a) 动态依赖审计：除 glibc / libgcc_s 外不允许出现任何 .so
LDD_OUT="$(ldd "$FF" 2>&1 || true)"
BAD_DEPS="$(printf '%s\n' "$LDD_OUT" \
  | awk '/=>/{print $1}' \
  | grep -Ev '^(libc|libm|libmvec|libdl|libpthread|librt|libresolv|libutil|libgcc_s)\.so|^ld-linux' || true)"
if [ -n "$BAD_DEPS" ]; then
  printf '%s\n' "$LDD_OUT" >&2
  fail "ffmpeg has non-glibc shared dependencies: ${BAD_DEPS}"
fi
echo "ok: ldd audit (glibc-only)"

ff_has() { # $1 = -encoders/-decoders/-filters/-protocols/-hwaccels/-demuxers, $2 = 名称
  # 注意：不能写成 `"$FF" ... | grep -q`。脚本开了 pipefail，grep -q 命中即退出会让
  # ffmpeg 收到 SIGPIPE（退出码 141），管道整体被判为失败，产生假阴性。
  local out
  out="$("$FF" -hide_banner "$1" 2>/dev/null)" || return 1
  [[ "$out" =~ (^|[[:space:]])${2}([[:space:]]|$) ]]
}
check_has() { # $1 = 列表选项, $2 = 名称
  if ff_has "$1" "$2"; then
    echo "ok: $1 $2"
  else
    fail "$1 missing ${2}"
  fi
}

# 7b) Rockchip 硬件解码/缩放必需项
check_has -hwaccels rkmpp
check_has -decoders hevc_rkmpp
check_has -decoders h264_rkmpp
check_has -encoders h264_rkmpp
check_has -encoders hevc_rkmpp
check_has -filters scale_rkrga
check_has -filters overlay_rkrga
check_has -filters vpp_rkrga
check_has -demuxers rtsp
"$FP" -version >/dev/null 2>&1 || fail "ffprobe did not run"
echo "ok: ffprobe runs"

# 7c) 已启用外部库的组件存在性检查
if [ "$BUILD_PROFILE" = "full" ]; then
  for lib in "${ENABLED_LIBS[@]}"; do
    case "$lib" in
      libx264)        check_has -encoders libx264 ;;
      libx265)        check_has -encoders libx265 ;;
      libvpx)         check_has -encoders libvpx-vp9 ;;
      libaom)         check_has -encoders libaom-av1 ;;
      libwebp)        check_has -encoders libwebp ;;
      libdav1d)       check_has -decoders libdav1d ;;
      libsvtav1)      check_has -encoders libsvtav1 ;;
      libopus)        check_has -encoders libopus ;;
      libvorbis)      check_has -encoders libvorbis ;;
      libmp3lame)     check_has -encoders libmp3lame ;;
      libsrt)         check_has -protocols srt ;;
      openssl)        check_has -protocols https ;;
      libzimg)        check_has -filters zscale ;;
      libass)         check_has -filters subtitles ;;
      libfreetype)    check_has -filters drawtext ;;
      libopenjpeg)    check_has -encoders libopenjpeg ;;   # 新版本仅保留编码器，解码由原生 jpeg2000 提供
      libxvid)        check_has -encoders libxvid ;;
      libfreetype|libharfbuzz) check_has -filters drawtext ;;
      libdrm|libfontconfig|libfribidi|zlib|bzlib|lzma) : ;;
      *) ;;
    esac
  done
fi

# ---------------------------------------------------------------------------
# 8) BUILD_INFO + 校验和
# ---------------------------------------------------------------------------
{
  echo "built_at_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host: $(uname -srm)"
  echo "compiler: $(gcc --version | sed -n '1p')"
  echo "build_profile: ${BUILD_PROFILE}"
  echo "ffmpeg_rockchip_branch: ${FFMPEG_BRANCH}"
  echo "ffmpeg_rockchip_commit: ${FF_REV}"
  echo "mpp_commit: ${MPP_REV}"
  echo "rga_commit: ${RGA_REV}"
  echo "dav1d_tag: ${DAV1D_TAG}"
  echo "svtav1_tag: ${SVTAV1_TAG}"
  echo "harfbuzz_tag: ${HARFBUZZ_TAG}"
  echo "libunibreak_tag: ${LIBUNIBREAK_TAG}"
  echo "enabled_libs: ${ENABLED_LIBS[*]:-(none)}"
  echo "skipped_libs: ${SKIPPED_LIBS[*]:-(none)}"
  echo "--- ldd ffmpeg ---"
  printf '%s\n' "${LDD_OUT}"
  echo "--- ffmpeg -version ---"
  "${DIST}/ffmpeg" -version | sed -n '1,20p'
  echo "--- ffmpeg -buildconf ---"
  "${DIST}/ffmpeg" -hide_banner -buildconf 2>/dev/null || true
} > "${DIST}/BUILD_INFO.txt"

( cd "$DIST" && sha256sum ffmpeg ffprobe > SHA256SUMS )

log "DONE"
ls -lh "$DIST"
