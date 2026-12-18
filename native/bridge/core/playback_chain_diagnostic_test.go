package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/beilunyang/openhongguo/sdk"
)

func TestResolvePlaybackWebRetiredChannelUsesDefault(t *testing.T) {
	v5ResetForTest()
	t.Cleanup(func() { setPlaybackChannel("") })
	for _, channel := range []string{"", "webplay", "v5"} {
		t.Run(channel, func(t *testing.T) {
			setPlaybackChannel(channel)
			v, err := methods["resolvePlaybackWeb"](context.Background(), nil,
				[]json.RawMessage{json.RawMessage("\"series\""), json.RawMessage("\"12345\""), json.RawMessage("\"720p\"")})
			if v != nil || !errors.Is(err, sdk.ErrPlaybackUnavailable) {
				t.Fatalf("应直接返回默认通道的取流失败: v=%v err=%v", v, err)
			}
			m := errorJSON(err)
			if m["code"] != "PLAYBACK_UNAVAILABLE" || m["diagnostic"] != "v5: hongguo-v5: unavailable: client-missing" {
				t.Fatalf("应保留默认通道的失败原因: %v", m)
			}
		})
	}
}

func TestPlaybackChannelErrorKeepsAuthenticationRequired(t *testing.T) {
	failure := fmt.Errorf("%w: %w", ErrV5Unavailable, sdk.ErrAuthenticationRequired)
	err := playbackChannelError(context.Background(), "v5", failure)
	if m := errorJSON(err); m["code"] != "AUTHENTICATION_REQUIRED" || m["retryable"] != false {
		t.Fatalf("明确的登录限制应保留: %v", m)
	}
}

// withDiagnostic 不改变错误语义：errors.Is / code / retryable 透传，信封只在
// 诊断非空时多出 diagnostic 字段。
func TestWithDiagnosticKeepsErrorContract(t *testing.T) {
	base := fmt.Errorf("%w: HTTP 403", sdk.ErrAuthenticationRequired)
	wrapped := withDiagnostic(base, "v5: down")
	if !errors.Is(wrapped, sdk.ErrAuthenticationRequired) || errors.Unwrap(wrapped) != base {
		t.Fatalf("应沿 Unwrap 链保留原错误: %v", wrapped)
	}
	if wrapped.Error() != base.Error() {
		t.Fatalf("message 不应变: %q", wrapped.Error())
	}
	m := errorJSON(wrapped)
	if m["code"] != "AUTHENTICATION_REQUIRED" || m["retryable"] != false || m["diagnostic"] != "v5: down" {
		t.Fatalf("code / retryable 应透传且带 diagnostic: %v", m)
	}
	limited := withDiagnostic(fmt.Errorf("%w: later", sdk.ErrRateLimited), "v5: down")
	if m := errorJSON(limited); m["code"] != "RATE_LIMITED" || m["retryable"] != true {
		t.Fatalf("可重试的错误包装后仍应可重试: %v", m)
	}

	// 无诊断：原样返回，信封不多字段。
	if got := withDiagnostic(base, ""); got != base {
		t.Fatal("诊断为空不应包装")
	}
	if got := withDiagnostic(nil, "x"); got != nil {
		t.Fatal("nil 错误不应被包装成非 nil")
	}
	if _, ok := errorJSON(base)["diagnostic"]; ok {
		t.Fatal("无诊断不应出现 diagnostic 字段")
	}
	if out := envelopeJSON(nil, base); strings.Contains(out, "diagnostic") {
		t.Fatalf("无诊断的信封形状不变: %s", out)
	}
}

func TestRestoreMissingPlaybackProfilePreservesExistingProfile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "profile.json")
	const original = `{"device_id":"123456789"}`
	if err := os.WriteFile(path, []byte(original), 0600); err != nil {
		t.Fatal(err)
	}
	client := new(sdk.Client)
	rememberProfilePath(client, path)
	t.Cleanup(func() { profilePaths.Delete(client) })

	if _, err := methods["restoreMissingPlaybackProfile"](context.Background(), client, nil); err != nil {
		t.Fatal(err)
	}
	stored, err := os.ReadFile(path)
	if err != nil || string(stored) != original {
		t.Fatalf("existing profile changed: %q, %v", stored, err)
	}
}

func TestPlaybackChannelErrorBoundsDiagnostic(t *testing.T) {
	err := fmt.Errorf("%w: response\n%s", ErrV5Unavailable, strings.Repeat("x", 500))
	m := errorJSON(playbackChannelError(context.Background(), "v5", err))
	diag := m["diagnostic"].(string)
	if len(diag) != len("v5: ")+240 || !strings.Contains(diag, "response ") || strings.Contains(diag, "\n") {
		t.Fatalf("应保留单行诊断并限制长度: %q", diag)
	}
}
