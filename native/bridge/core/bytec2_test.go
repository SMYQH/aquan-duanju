package core

import (
	"strings"
	"testing"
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
	args := buildBytevc2Args("ffmpeg", o, "/tmp/out.mp4")
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "-decryption_key 00112233445566778899aabbccddeeff") {
		t.Fatalf("missing decryption key: %s", joined)
	}
	if !strings.Contains(joined, "User-Agent: Mozilla/5.0 test") || !strings.Contains(joined, "Referer: https://example.com/") {
		t.Fatalf("missing UA/Referer headers: %s", joined)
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

	// 明文分集（无 key）不能带 -decryption_key。
	o.DecKey = ""
	args = buildBytevc2Args("ffmpeg", o, "/tmp/out.mp4")
	if strings.Contains(strings.Join(args, " "), "-decryption_key") {
		t.Fatal("plaintext stream must not carry -decryption_key")
	}
}
