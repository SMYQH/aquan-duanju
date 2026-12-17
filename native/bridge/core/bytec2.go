// Package core 的 bytevc2 本地转码模块。
//
// bytevc2/bvc2 是字节自研编码，开源 mpv/ffmpeg 内核无解码器。本模块用带
// bvc2 解码器的 ffmpeg（见 scripts/build_bvc2_ffmpeg.py）把加密流解密并
// 转成 H.264/AAC mp4，落到本地缓存供播放器直接播放。
//
// 设计要点：
//   - **先用 Go 下载整集到临时文件**，再让 ffmpeg 用 file 协议转码。
//     自建的 bvc2 ffmpeg 是精简构建（--disable-network，只有 file/pipe），
//     不能直接拉 https 直链，也不能用 -reconnect 等 HTTP 选项；Go 侧
//     net/http 天然支持 TLS/UA/Referer，也复用 App 的网络栈。
//   - 复用 castrelay 的 findFFmpeg / x264VideoParams；
//   - 缓存键 = SHA256(episodeID + url + decKey + 工具版本)，命中直接返回；
//   - 10 分钟总超时、大小上限（128MB~1GB 随时长）、显式取消；
//   - 失败一律返回 sentinel（TRANSCODE_*），不静默、不落 UNKNOWN。
package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

var (
	ErrBytevc2Unavailable = errors.New("bytevc2: transcoder unavailable")
	ErrBytevc2Timeout     = errors.New("bytevc2: transcode timeout")
	ErrBytevc2TooLarge    = errors.New("bytevc2: transcode result too large")
	ErrBytevc2Cancelled   = errors.New("bytevc2: transcode cancelled")
	ErrBytevc2Failed      = errors.New("bytevc2: transcode failed")
)

const (
	bytevc2ToolVersion = "bvc2-librempeg-2" // 2：改为 Go 下载 + file 协议输入
	// 源片下载上限（非转码产物上限）：1080p/75s 实测约 10MB，给足长剧余量。
	bytevc2SourceLimit = int64(2048) * 1024 * 1024
)

// bytevc2Options 是 transcodeBytevc2 的输入。
type bytevc2Options struct {
	URL       string `json:"url"`
	BackupURL string `json:"backupUrl"`
	DecKey    string `json:"decKey"` // 16 字节十六进制，为空表示明文
	UserAgent string `json:"userAgent"`
	Referer   string `json:"referer"`
	EpisodeID string `json:"episodeId"`
	Duration  int    `json:"durationSec"`
	// CacheDir 是转码产物目录（Dart 传 path_provider 临时目录）。
	// Android 没有 TMPDIR / 可用的 UserCacheDir，必须由调用方给可写目录。
	CacheDir string `json:"cacheDir"`
}

type bytevc2Result struct {
	FileURL string `json:"fileUrl"`
	Cached  bool   `json:"cached"`
}

// 进行中的转码任务：key = 缓存键，支持显式取消。
var (
	bytevc2Mu    sync.Mutex
	bytevc2Tasks = map[string]*bytevc2Task{}
)

type bytevc2Task struct {
	cancel context.CancelFunc
	done   chan struct{}
	result any
	err    error
}

func cancelBytevc2(cacheKey string) {
	bytevc2Mu.Lock()
	defer bytevc2Mu.Unlock()
	if task := bytevc2Tasks[cacheKey]; task != nil {
		task.cancel()
	}
}

func bytevc2CacheKey(o bytevc2Options) string {
	h := sha256.New()
	for _, s := range []string{bytevc2ToolVersion, o.EpisodeID, o.URL, o.DecKey} {
		_, _ = h.Write([]byte(s))
		_, _ = h.Write([]byte{0})
	}
	return hex.EncodeToString(h.Sum(nil))
}

func bytevc2LimitBytes(durationSec int) int64 {
	base := int64(128) * 1024 * 1024
	if durationSec <= 0 {
		return base
	}
	limit := int64(durationSec) * 2200 * 1024 // 2.2MB/s
	if limit < base {
		limit = base
	}
	if limit > int64(1024)*1024*1024 {
		limit = int64(1024) * 1024 * 1024
	}
	return limit
}

// transcodeBytevc2 把 bytevc2 流转成 H.264/AAC mp4，返回本地文件路径。
// 调用方（Dart）负责把 fileUrl 交给 media_kit 播放。
func transcodeBytevc2(ctx context.Context, raw string) (result any, resultErr error) {
	var o bytevc2Options
	if err := json.Unmarshal([]byte(raw), &o); err != nil {
		return nil, fmt.Errorf("%w: bad options: %v", ErrBytevc2Failed, err)
	}
	ffmpeg, err := findBytevc2FFmpeg()
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBytevc2Unavailable, err)
	}
	key := bytevc2CacheKey(o)

	// 缓存目录：设备档案同级 bytevc2-cache（由 profilePath 推导，与 castrelay 一致）。
	dir, err := bytevc2CacheDir(o.CacheDir)
	if err != nil {
		return nil, fmt.Errorf("%w: cache dir: %v", ErrBytevc2Failed, err)
	}
	out := filepath.Join(dir, key+".mp4")
	// media_kit 的 Media() 直接接受裸本地路径（见 player_screen.dart:2955），
	// 不用 file:// URI —— Windows 上 file:///C:\... 会被 mpv 当成未知协议。
	localURL := out
	if st, statErr := os.Stat(out); statErr == nil && st.Size() > 0 && st.Size() < bytevc2LimitBytes(o.Duration) {
		return bytevc2Result{FileURL: localURL, Cached: true}, nil
	}

	// 下载 + 转码共用一个总超时：下载通常几秒~几十秒，转码 15~60s。
	tctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	bytevc2Mu.Lock()
	if running := bytevc2Tasks[key]; running != nil {
		bytevc2Mu.Unlock()
		select {
		case <-running.done:
			return running.result, running.err
		case <-tctx.Done():
			return nil, bytevc2ContextError(tctx.Err())
		}
	}
	task := &bytevc2Task{cancel: cancel, done: make(chan struct{})}
	bytevc2Tasks[key] = task
	bytevc2Mu.Unlock()
	defer func() {
		bytevc2Mu.Lock()
		task.result, task.err = result, resultErr
		close(task.done)
		delete(bytevc2Tasks, key)
		bytevc2Mu.Unlock()
	}()

	// 关键：自建 bvc2 ffmpeg 没有网络栈，必须由 Go 先下载源片。
	src, dlErr := downloadBytevc2Source(tctx, o)
	if dlErr != nil {
		if err := tctx.Err(); err != nil {
			return nil, bytevc2ContextError(err)
		}
		return nil, fmt.Errorf("%w: download: %v", ErrBytevc2Failed, dlErr)
	}
	defer os.Remove(src)

	part, err := os.CreateTemp(dir, key+"-*.part")
	if err != nil {
		return nil, fmt.Errorf("%w: temp file: %v", ErrBytevc2Failed, err)
	}
	tmp := part.Name()
	defer os.Remove(tmp)
	if err := part.Close(); err != nil {
		return nil, fmt.Errorf("%w: temp file close: %v", ErrBytevc2Failed, err)
	}
	args := buildBytevc2Args(ffmpeg, o, src, tmp)
	cmd := exec.CommandContext(tctx, args[0], args[1:]...)
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, fmt.Errorf("%w: stderr pipe: %v", ErrBytevc2Failed, err)
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBytevc2Unavailable, err)
	}

	// 并发读 stderr 防止管道写满阻塞子进程；保留尾部用于诊断。
	// 必须读完整（ffmpeg 的首行往往只是 "[AVFormatContext @ ...]"，真正原因在后文）。
	stderrCh := make(chan string, 1)
	go func() {
		var sb strings.Builder
		buf := make([]byte, 8192)
		for {
			n, rerr := stderr.Read(buf)
			if n > 0 {
				if sb.Len() < 64*1024 {
					sb.Write(buf[:n])
				}
			}
			if rerr != nil {
				break
			}
		}
		stderrCh <- sb.String()
	}()

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	limit := bytevc2LimitBytes(o.Duration)
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	var waitErr error
loop:
	for {
		select {
		case waitErr = <-done:
			break loop
		case <-tctx.Done():
			_ = cmd.Process.Kill()
			<-done
			return nil, bytevc2ContextError(tctx.Err())
		case <-ticker.C:
			if st, statErr := os.Stat(tmp); statErr == nil && st.Size() >= limit {
				_ = cmd.Process.Kill()
				<-done
				return nil, ErrBytevc2TooLarge
			}
		}
	}
	if err := tctx.Err(); err != nil {
		return nil, bytevc2ContextError(err)
	}
	if waitErr != nil {
		detail := ""
		select {
		case detail = <-stderrCh:
		default:
		}
		return nil, fmt.Errorf("%w: %v (%s)", ErrBytevc2Failed, waitErr, redactUrls(strings.TrimSpace(detail)))
	}
	if st, statErr := os.Stat(tmp); statErr != nil || st.Size() == 0 || st.Size() >= limit {
		return nil, fmt.Errorf("%w: empty or oversized output", ErrBytevc2Failed)
	}
	if err := os.Rename(tmp, out); err != nil {
		return nil, fmt.Errorf("%w: rename: %v", ErrBytevc2Failed, err)
	}
	return bytevc2Result{FileURL: localURL, Cached: false}, nil
}

func bytevc2ContextError(err error) error {
	if errors.Is(err, context.Canceled) {
		return ErrBytevc2Cancelled
	}
	return ErrBytevc2Timeout
}

// buildBytevc2Args 构造转码命令。input 必须是本地文件路径：
// 自建 bvc2 ffmpeg 只启用了 file/pipe 协议，不能直接吃 http(s) 直链，
// 也不能带 -reconnect/-rw_timeout 等 HTTP 输入选项（会 Unrecognized option）。
func buildBytevc2Args(ffmpeg string, o bytevc2Options, input, out string) []string {
	args := []string{ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin"}
	if o.DecKey != "" {
		args = append(args, "-decryption_key", o.DecKey)
	}
	args = append(args,
		"-i", input,
		"-map", "0:v:0", "-map", "0:a:0?",
		"-c:v", "libx264", "-preset", "ultrafast", "-crf", "25",
		"-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart",
		// 输出文件名带 .part 后缀，ffmpeg 无法从扩展名推断容器，必须显式指定。
		"-f", "mp4",
		"-y", out)
	return args
}

// downloadBytevc2Source 用 Go 的 HTTP 栈把整集下载到临时文件，返回路径。
// 主地址失败自动试备用地址；带 UA/Referer（红果 CDN 偶尔校验）。
// 大小上限 2GB（防异常地址写爆磁盘），超限即中止。
func downloadBytevc2Source(ctx context.Context, o bytevc2Options) (string, error) {
	urls := make([]string, 0, 2)
	if o.URL != "" {
		urls = append(urls, o.URL)
	}
	if o.BackupURL != "" && o.BackupURL != o.URL {
		urls = append(urls, o.BackupURL)
	}
	if len(urls) == 0 {
		return "", errors.New("no source url")
	}
	var lastErr error
	for _, raw := range urls {
		path, err := downloadOneBytevc2Source(ctx, raw, o)
		if err == nil {
			return path, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no source url")
	}
	return "", lastErr
}

func downloadOneBytevc2Source(ctx context.Context, raw string, o bytevc2Options) (string, error) {
	if _, err := url.ParseRequestURI(raw); err != nil {
		return "", fmt.Errorf("invalid url: %w", err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
	if err != nil {
		return "", err
	}
	ua := o.UserAgent
	if ua == "" {
		// 红果 CDN 一般不看 UA，但空 UA 在少数边缘节点会被拒；给个常见 UA 兜底。
		ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
			"(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
	}
	req.Header.Set("User-Agent", ua)
	if o.Referer != "" {
		req.Header.Set("Referer", o.Referer)
	}
	client := &http.Client{} // 超时由 ctx 控制；不复用全局 client 的代理设置
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return "", fmt.Errorf("http %d", resp.StatusCode)
	}
	f, err := os.CreateTemp("", "aquan-bvc2-src-*.mp4")
	if err != nil {
		return "", err
	}
	name := f.Name()
	written, copyErr := io.Copy(f, io.LimitReader(resp.Body, bytevc2SourceLimit+1))
	closeErr := f.Close()
	if copyErr != nil {
		_ = os.Remove(name)
		return "", copyErr
	}
	if closeErr != nil {
		_ = os.Remove(name)
		return "", closeErr
	}
	if written == 0 {
		_ = os.Remove(name)
		return "", errors.New("empty response")
	}
	if written > bytevc2SourceLimit {
		_ = os.Remove(name)
		return "", fmt.Errorf("source exceeds %d bytes", bytevc2SourceLimit)
	}
	return name, nil
}

// bytevc2CacheDir 解析转码产物目录。
// 优先用调用方给的可写目录（Dart 的 path_provider 临时目录，Android 必需），
// 其次 os.UserCacheDir()，最后 os.TempDir()——任一成功即可。
func bytevc2CacheDir(preferred string) (string, error) {
	var bases []string
	if preferred != "" {
		bases = append(bases, preferred)
	}
	if base, err := os.UserCacheDir(); err == nil && base != "" {
		bases = append(bases, base)
	}
	bases = append(bases, os.TempDir())

	var lastErr error
	for _, base := range bases {
		dir := filepath.Join(base, "bytevc2-cache")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			lastErr = err
			continue
		}
		return dir, nil
	}
	if lastErr == nil {
		lastErr = errors.New("no writable cache dir")
	}
	return "", lastErr
}

// findBytevc2FFmpeg 只认**带 bvc2 解码器**的转码专用二进制，与投屏中继用的
// findFFmpeg 严格分开：
//   - 中继需要 http 输入 + HLS 输出，而 bvc2 精简构建没有网络栈与 HLS muxer；
//   - 反过来普通 ffmpeg 不认识 bvc2，会报 "no decoder found for: none"。
//
// 查找顺序：AQUAN_BVC2_FFMPEG → Android nativeLibraryDir/libbvc2ffmpeg.so
// → exe 同目录 bvc2-ffmpeg.exe（Release 分发名）→ AQUAN_FFMPEG（测试可指向
// bvc2 版）→ exe 同目录 ffmpeg.exe（兼容旧布局）→ PATH。
func findBytevc2FFmpeg() (string, error) {
	if p := os.Getenv("AQUAN_BVC2_FFMPEG"); isExecutableFile(p) {
		return p, nil
	}
	// Android：二进制由 jniLibs 打包、系统解压到 nativeLibraryDir，
	// 文件名 libbvc2ffmpeg.so（PIE 可执行文件，改名只为进 nativeLibraryDir）。
	if dir := nativeLibraryDir(); dir != "" {
		for _, name := range []string{"libbvc2ffmpeg.so", "bvc2-ffmpeg"} {
			p := filepath.Join(dir, name)
			if isExecutableFile(p) {
				return p, nil
			}
		}
	}
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		for _, name := range []string{"bvc2-ffmpeg.exe", "bvc2-ffmpeg"} {
			if p := filepath.Join(dir, name); isExecutableFile(p) {
				return p, nil
			}
		}
	}
	if p := os.Getenv("AQUAN_FFMPEG"); isExecutableFile(p) {
		return p, nil
	}
	if exe, err := os.Executable(); err == nil {
		for _, name := range []string{"ffmpeg.exe", "ffmpeg"} {
			p := filepath.Join(filepath.Dir(exe), name)
			if isExecutableFile(p) {
				return p, nil
			}
		}
	}
	return exec.LookPath("ffmpeg")
}

// 供诊断：返回当前 ffmpeg 路径与缓存目录（不启动转码）。
func bytevc2Status() (any, error) {
	ffmpeg, err := findBytevc2FFmpeg()
	if err != nil {
		return map[string]any{"available": false, "reason": err.Error()}, nil
	}
	dir, _ := bytevc2CacheDir("")
	return map[string]any{"available": true, "ffmpeg": ffmpeg, "cacheDir": dir}, nil
}
