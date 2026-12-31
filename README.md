# rk-ffmpeg-builds

用 GitHub Actions 在 **arm64 原生 runner**（`ubuntu-24.04-arm` + `debian:trixie` 容器）上构建
[nyanmisaka/ffmpeg-rockchip](https://github.com/nyanmisaka/ffmpeg-rockchip)，产出 aarch64 的
`ffmpeg` 与 `ffprobe`。除 glibc / libgcc_s 外全部静态链接，单文件即可运行。

## 产物

构建完成后可从 Release 匿名下载（`<branch>` 默认 `9.1`，`<profile>` 默认 `full`）：

```
https://github.com/TedLing/rk-ffmpeg-builds/releases/download/build-<branch>-<profile>/
  ffmpeg  ffprobe  SHA256SUMS  BUILD_INFO.txt
```

```bash
curl -fL -O https://github.com/TedLing/rk-ffmpeg-builds/releases/download/build-9.1-full/ffmpeg
curl -fL -O https://github.com/TedLing/rk-ffmpeg-builds/releases/download/build-9.1-full/ffprobe
curl -fL -O https://github.com/TedLing/rk-ffmpeg-builds/releases/download/build-9.1-full/SHA256SUMS
curl -fL -O https://github.com/TedLing/rk-ffmpeg-builds/releases/download/build-9.1-full/BUILD_INFO.txt
sha256sum -c SHA256SUMS
```

`BUILD_INFO.txt` 记录上游 commit、实际启用的库、被跳过的库及 `ldd` 输出。

## 构建档位（`BUILD_PROFILE`）

| 档位 | 内容 |
|---|---|
| **full**（默认） | Rockchip 硬解硬转 + 常用软编软解/滤镜（见下） |
| **minimal** | 仅 `rkmpp` + `rkrga` + `libdrm` |

full 档位包含（全部静态链接）：

- **Rockchip**：`--enable-rkmpp`（h264/hevc/av1/vp8/vp9/mjpeg/mpeg* 硬解，h264/hevc/mjpeg 硬编）、
  `--enable-rkrga`（`scale_rkrga` / `overlay_rkrga` / `vpp_rkrga`）、libdrm（`drm_prime` 硬件帧）
- **视频编码**：libx264、libx265、libxvid、libvpx、libaom、SVT-AV1、libwebp
- **视频解码**：libdav1d、libopenjpeg
- **音频**：libopus、libvorbis、libmp3lame
- **滤镜/文本**：libzimg（`zscale`）、libfreetype + libfontconfig + libfribidi（`drawtext`）、
  libass（`subtitles`/`ass`，harfbuzz 与 libunibreak 由源码静态编译）
- **协议/容器**：openssl（https/tls）、libsrt、zlib/bzip2/lzma，以及 FFmpeg 内置的 rtsp/rtmp/hls/dash/mp4/mkv/ts 等

不在 full 档位中：libsoxr、librist、librtmp、libfdk-aac（nonfree）。需要时在
`scripts/build-ffmpeg-rockchip.sh` 的 `PC_LIBS` 或源码构建段追加。

脚本对每个可选库做静态可达性探测：`pkg-config --libs --static` 中任一 `-l` 找不到对应 `.a`
即跳过该库并记入 `BUILD_INFO.txt` 的 `skipped_libs`，不会使整个构建失败；源码补齐的
dav1d、SVT-AV1、harfbuzz、libunibreak 同样独立降级。

## 上游版本（固定在 workflow env 与脚本默认值）

| 组件 | 版本 / 提交 |
|---|---|
| ffmpeg-rockchip | 分支 `9.1`（`9f4b3ed3`） |
| nyanmisaka/mpp (`jellyfin-mpp`) | `848b885f95587994a53216e435f650041a894e31` |
| nyanmisaka/rk-mirrors (`jellyfin-rga`) | `1d330cc28551943bed3380261a5a9c6fbd58ff53` |
| dav1d | `1.6.0` |
| SVT-AV1 | `v4.3.1` |
| harfbuzz | `15.2.0` |
| libunibreak | `libunibreak_8_0_1` |

## 触发构建

- Actions → **Build ffmpeg-rockchip (aarch64)** → Run workflow，选 `ffmpeg_branch` 与 `build_profile`；
- 推送 `v*` tag 也会触发，使用默认档位。

构建约 25～40 分钟（full）/ 8～12 分钟（minimal），产物发布到 prerelease `build-<branch>-<profile>`，
同时上传 Actions Artifact（需登录）。

## 本地构建

需要 arm64 Linux 及 workflow 中列出的 apt 依赖：

```bash
BUILD_PROFILE=full FFMPEG_BRANCH=9.1 bash scripts/build-ffmpeg-rockchip.sh
# 产物在 dist/：ffmpeg、ffprobe、SHA256SUMS、BUILD_INFO.txt
```

## 仓库结构

```
.github/workflows/build-ffmpeg.yml   # CI：arm64 原生构建、缓存、smoke test、artifact + release
scripts/build-ffmpeg-rockchip.sh     # 构建脚本：MPP → RGA → 源码补齐库 → 静态探测 → ffmpeg → 自检 → 打包
```
