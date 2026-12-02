// Package core 的 bytevc2 本地转码模块。
//
// bytevc2/bvc2 是字节自研编码，开源 mpv/ffmpeg 内核无解码器。本模块用带
// bvc2 解码器的 ffmpeg（见 scripts/build_bvc2_ffmpeg.py）把加密流解密并
// 转成 H.264/AAC mp4，落到本地缓存供播放器直接播放。
//
// 设计要点：
//   - 复用 castrelay 的 findFFmpeg / relayInputArgs / x264VideoParams；
//   - 缓存键 = SHA256(episodeID + url + decKey + 工具版本)，命中直接返回；
//   - 5 分钟超时、大小上限（128MB~1GB 随时长）、显式取消；
//   - 失败一律返回 sentinel（TRANSCODE_*），不静默、不落 UNKNOWN。
package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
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

const bytevc2ToolVersion = "bvc2-librempeg-1"

// bytevc2Options 是 transcodeBytevc2 的输入。
type bytevc2Options struct {
	URL       string `json:"url"`
	BackupURL string `json:"backupUrl"`
	DecKey    string `json:"decKey"` // 16 字节十六进制，为空表示明文
	UserAgent string `json:"userAgent"`
	Referer   string `json:"referer"`
	EpisodeID string `json:"episodeId"`
	Duration  int    `json:"durationSec"`
}

type bytevc2Result struct {
	FileURL string `json:"fileUrl"`
	Cached  bool   `json:"cached"`
}

// 进行中的转码任务：key = 缓存键，支持显式取消。
var (
	bytevc2Mu    sync.Mutex
	bytevc2Tasks = map[string]context.CancelFunc{}
)

func cancelBytevc2(cacheKey string) {
	bytevc2Mu.Lock()
	defer bytevc2Mu.Unlock()
	if cancel, ok := bytevc2Tasks[cacheKey]; ok {
		cancel()
		delete(bytevc2Tasks, cacheKey)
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
func transcodeBytevc2(ctx context.Context, raw string) (any, error) {
	var o bytevc2Options
	if err := json.Unmarshal([]byte(raw), &o); err != nil {
		return nil, fmt.Errorf("%w: bad options: %v", ErrBytevc2Failed, err)
	}
	ffmpeg, err := findFFmpeg()
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBytevc2Unavailable, err)
	}
	key := bytevc2CacheKey(o)

	// 缓存目录：设备档案同级 bytevc2-cache（由 profilePath 推导，与 castrelay 一致）。
	dir, err := bytevc2CacheDir()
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

	tctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	bytevc2Mu.Lock()
	bytevc2Tasks[key] = cancel
	bytevc2Mu.Unlock()
	defer func() {
		cancel()
		bytevc2Mu.Lock()
		delete(bytevc2Tasks, key)
		bytevc2Mu.Unlock()
	}()

	tmp := out + ".part"
	_ = os.Remove(tmp)
	args := buildBytevc2Args(ffmpeg, o, tmp)
	cmd := exec.CommandContext(tctx, args[0], args[1:]...)
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, fmt.Errorf("%w: stderr pipe: %v", ErrBytevc2Failed, err)
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBytevc2Unavailable, err)
	}

	// 并发读 stderr 防止管道写满阻塞子进程；只保留尾部用于诊断。
	stderrCh := make(chan string, 1)
	go func() {
		buf := make([]byte, 8192)
		n, _ := stderr.Read(buf)
		stderrCh <- string(buf[:n])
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
			if errors.Is(ctx.Err(), context.Canceled) {
				return nil, ErrBytevc2Cancelled
			}
			return nil, ErrBytevc2Timeout
		case <-ticker.C:
			if st, statErr := os.Stat(tmp); statErr == nil && st.Size() >= limit {
				_ = cmd.Process.Kill()
				<-done
				_ = os.Remove(tmp)
				return nil, ErrBytevc2TooLarge
			}
		}
	}
	if waitErr != nil {
		detail := ""
		select {
		case detail = <-stderrCh:
		default:
		}
		_ = os.Remove(tmp)
		return nil, fmt.Errorf("%w: %v (%s)", ErrBytevc2Failed, waitErr, redactUrls(strings.TrimSpace(detail)))
	}
	if st, statErr := os.Stat(tmp); statErr != nil || st.Size() == 0 || st.Size() >= limit {
		_ = os.Remove(tmp)
		return nil, fmt.Errorf("%w: empty or oversized output", ErrBytevc2Failed)
	}
	if err := os.Rename(tmp, out); err != nil {
		_ = os.Remove(tmp)
		return nil, fmt.Errorf("%w: rename: %v", ErrBytevc2Failed, err)
	}
	return bytevc2Result{FileURL: localURL, Cached: false}, nil
}

func buildBytevc2Args(ffmpeg string, o bytevc2Options, out string) []string {
	input := o.URL
	if input == "" {
		input = o.BackupURL
	}
	args := []string{ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin"}
	// 签名直链可能校验 UA/Referer（与 castrelay 同款 headers 注入）。
	var headers string
	if o.UserAgent != "" {
		headers += "User-Agent: " + o.UserAgent + "\r\n"
	}
	if o.Referer != "" {
		headers += "Referer: " + o.Referer + "\r\n"
	}
	if headers != "" {
		args = append(args, "-headers", headers)
	}
	if o.DecKey != "" {
		args = append(args, "-decryption_key", o.DecKey)
	}
	args = append(args, relayInputArgs(input)...)
	args = append(args,
		"-i", input,
		"-map", "0:v:0", "-map", "0:a:0?",
		"-c:v", "libx264", "-preset", "ultrafast", "-crf", "25",
		"-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart",
		"-y", out)
	return args
}

func bytevc2CacheDir() (string, error) {
	base, err := os.UserCacheDir()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(base, "aquan-duanju", "bytevc2-cache")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	return dir, nil
}

// 供诊断：返回当前 ffmpeg 路径与缓存目录（不启动转码）。
func bytevc2Status() (any, error) {
	ffmpeg, err := findFFmpeg()
	if err != nil {
		return map[string]any{"available": false, "reason": err.Error()}, nil
	}
	dir, _ := bytevc2CacheDir()
	return map[string]any{"available": true, "ffmpeg": ffmpeg, "cacheDir": dir}, nil
}
