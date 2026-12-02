package core

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func TestBytevc2CacheKeyStableAndDistinct(t *testing.T) {
	o := bytevc2Options{EpisodeID: "ep1", URL: "https://x/v", DecKey: "aabb"}
	k1 := bytevc2CacheKey(o)
	k2 := bytevc2CacheKey(o)
	if k1 != k2 || len(k1) != 64 {
		t.Fatalf("unstable or malformed cache key: %q / %q", k1, k2)
	}
	o.DecKey = "ccdd"
	if bytevc2CacheKey(o) == k1 {
		t.Fatal("different key material must produce different cache key")
	}
}

func TestBytevc2LimitBytes(t *testing.T) {
	if got := bytevc2LimitBytes(0); got != 128*1024*1024 {
		t.Fatalf("default limit: got %d", got)
	}
	if got := bytevc2LimitBytes(100000); got != 1024*1024*1024 {
		t.Fatalf("cap limit: got %d", got)
	}
	if got := bytevc2LimitBytes(60); got <= 128*1024*1024 {
		t.Fatalf("60s limit should exceed default: got %d", got)
	}
}

func TestBuildBytevc2Args(t *testing.T) {
	o := bytevc2Options{
		URL:       "https://cdn.example/a.mp4",
		DecKey:    "00112233445566778899aabbccddeeff",
		UserAgent: "Mozilla/5.0 test",
		Referer:   "https://example.com/",
		EpisodeID: "ep1",
	}
	args := buildBytevc2Args("ffmpeg", o, "/tmp/src.mp4", "/tmp/out.mp4")
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "-decryption_key 00112233445566778899aabbccddeeff") {
		t.Fatalf("missing decryption key: %s", joined)
	}
	if !strings.Contains(joined, "libx264") || !strings.Contains(joined, "aac") {
		t.Fatalf("missing encoders: %s", joined)
	}
	if !strings.Contains(joined, "+faststart") {
		t.Fatalf("missing faststart: %s", joined)
	}
	if !strings.Contains(joined, "/tmp/out.mp4") {
		t.Fatalf("missing output: %s", joined)
	}
	// 输出名带 .part 后缀时必须显式 -f mp4，否则 ffmpeg 无法推断容器。
	if !strings.Contains(joined, "-f mp4") {
		t.Fatalf("missing explicit -f mp4: %s", joined)
	}
	// 输入必须是本地文件：不能再出现 http(s) 直链或 HTTP 输入选项。
	for _, bad := range []string{"https://cdn.example/a.mp4", "-reconnect", "-rw_timeout", "-headers"} {
		if strings.Contains(joined, bad) {
			t.Fatalf("args must not contain %q (ffmpeg has no network stack): %s", bad, joined)
		}
	}

	// 明文分集（无 key）不能带 -decryption_key。
	o.DecKey = ""
	args = buildBytevc2Args("ffmpeg", o, "/tmp/src.mp4", "/tmp/out.mp4")
	if strings.Contains(strings.Join(args, " "), "-decryption_key") {
		t.Fatal("plaintext stream must not carry -decryption_key")
	}
}

func TestDownloadBytevc2Source(t *testing.T) {
	payload := []byte("fake-mp4-payload-for-download-test")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("User-Agent") == "" {
			t.Error("missing User-Agent on download")
		}
		if r.Header.Get("Referer") != "https://example.com/" {
			t.Errorf("unexpected Referer: %q", r.Header.Get("Referer"))
		}
		_, _ = w.Write(payload)
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	path, err := downloadBytevc2Source(ctx, bytevc2Options{
		URL:     srv.URL + "/a.mp4",
		Referer: "https://example.com/",
	})
	if err != nil {
		t.Fatalf("download failed: %v", err)
	}
	defer os.Remove(path)
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read downloaded file: %v", err)
	}
	if string(got) != string(payload) {
		t.Fatalf("payload mismatch: got %q", got)
	}
}

func TestDownloadBytevc2SourceBackupFallback(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/bad.mp4" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		_, _ = w.Write([]byte("backup-ok"))
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	path, err := downloadBytevc2Source(ctx, bytevc2Options{
		URL:       srv.URL + "/bad.mp4",
		BackupURL: srv.URL + "/good.mp4",
	})
	if err != nil {
		t.Fatalf("backup fallback failed: %v", err)
	}
	defer os.Remove(path)
	got, _ := os.ReadFile(path)
	if string(got) != "backup-ok" {
		t.Fatalf("expected backup payload, got %q", got)
	}
}

func TestDownloadBytevc2SourceRejectsEmpty(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := downloadBytevc2Source(ctx, bytevc2Options{URL: srv.URL + "/empty.mp4"}); err == nil {
		t.Fatal("expected error for empty response")
	}
}
