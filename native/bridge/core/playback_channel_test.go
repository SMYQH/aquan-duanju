package core

import "testing"

// 通道配置归一化：未知值一律回落到空（默认 v5），保证配置写错不会一集都播不了。
func TestPlaybackChannelNormalization(t *testing.T) {
	cases := map[string]string{
		"":          "",
		"v5":        "v5",
		"webplay":   "", // 已移除的配置回到默认通道
		"appchain":  "appchain",
		"video_tab": "", // 未知值 → 默认全链
		"V5":        "", // 大小写敏感，配置写错按默认处理
	}
	for in, want := range cases {
		setPlaybackChannel(in)
		if got := currentPlaybackChannel(); got != want {
			t.Errorf("setPlaybackChannel(%q): got %q, want %q", in, got, want)
		}
	}
	setPlaybackChannel("")
}
