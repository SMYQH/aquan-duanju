# Windows bytevc2 转码专用 ffmpeg

`bvc2-ffmpeg-x64.exe`：带 `bvc2` 解码器的精简 ffmpeg，供红果 bytevc2 分集
本地转码（解密 + 转 H.264/AAC）使用。

- **纳入版本控制**：`scripts/build_windows.py` 优先从这里取，保证 CI（tag 触发
  的四端构建）也能把它打进 Windows 产物；本机 `scripts/build_bvc2_ffmpeg.sh`
  的产物 `build/bvc2-ffmpeg/x64/ffmpeg.exe` 作为次选。
- **不要改名成 `ffmpeg.exe`**：它是精简构建（只有 file/pipe 协议、无网络栈、
  无 HLS muxer），会顶掉投屏中继需要的 ffmpeg（要拉 http 直链并输出 HLS）。
  查找函数是 `findBytevc2FFmpeg()`，与中继的 `findFFmpeg()` 严格分开。

| 项 | 值 |
|---|---|
| 来源 | librempeg 主线 `3c6e03253f529ce4ff6c2c7740b4507cff29ffff`（自带 ff_bvc2_decoder，无需补丁） |
| 版本串 | `ffmpeg version git-2026-11-27-c3a01b9` |
| 大小 | 10,647,566 B |
| SHA256 | `0bce25ec990424e17f2b499bbfe9e01461242e02b154f90e7f40b9ba1b5e4083` |
| 许可 | AGPL v3 / GPL v3 / version3（librempeg + x264） |
