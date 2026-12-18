package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/beilunyang/openhongguo/sdk"
	"github.com/beilunyang/openhongguo/sdk/model"
)

func TestVersionReturnsNonEmpty(t *testing.T) {
	if Version == "" {
		t.Fatal("Version 为空")
	}
}

func TestNewReturnsHandle(t *testing.T) {
	h := mustCreateClient(t)
	if h == 0 {
		t.Fatal("New 返回了 0 句柄")
	}
}

func TestNewRejectsBadConfig(t *testing.T) {
	out := New(filepath.Join(t.TempDir(), "device.json"), "{bad json")
	env := decode(t, out)
	if env.Error == nil {
		t.Fatal("坏 config 应返回 error 信封")
	}
	if env.Error["code"] != "INVALID_OPTIONS" {
		t.Fatalf("code = %v, want INVALID_OPTIONS", env.Error["code"])
	}
}

func TestCallUnknownHandle(t *testing.T) {
	env := decode(t, Call(4242, "hotSearch", ""))
	if env.Error == nil || env.Error["code"] != "INVALID_OPTIONS" {
		t.Fatalf("未知句柄应返回 INVALID_OPTIONS，得到 %v", env)
	}
}

func TestCallUnknownMethod(t *testing.T) {
	h := mustCreateClient(t)
	env := decode(t, Call(h, "noSuchMethod", ""))
	if env.Error == nil || env.Error["code"] != "INVALID_OPTIONS" {
		t.Fatalf("未知方法应返回 INVALID_OPTIONS，得到 %v", env)
	}
}

func TestEnvelopeJSONErrorDropsResult(t *testing.T) {
	out := envelopeJSON("kept", errFake)
	if strings.Contains(out, `"result"`) {
		t.Fatalf("错误信封不应携带 result: %s", out)
	}
	if !strings.Contains(out, `"code"`) {
		t.Fatalf("错误信封缺少 code: %s", out)
	}
	if out := envelopeJSON(nil, nil); out != `{"result":null}` {
		t.Fatalf("空结果应编为 {\"result\":null}: %s", out)
	}
}

// 取流空响应必须有自己的错误码：ANONYMOUS_LIMITED 在 UI 上是「设备配额用尽，
// 去重置设备」，而取流接口返回空 body 的原因未公开，不能复用那条文案。
func TestPlaybackUnavailableHasOwnCode(t *testing.T) {
	m := errorJSON(sdk.ErrPlaybackUnavailable)
	if m["code"] != "PLAYBACK_UNAVAILABLE" {
		t.Fatalf("code = %v, want PLAYBACK_UNAVAILABLE", m["code"])
	}
	if errors.Is(sdk.ErrPlaybackUnavailable, sdk.ErrAnonymousLimited) {
		t.Fatal("取流不可用不能 wrap ErrAnonymousLimited，否则会被当成设备配额错误")
	}
	if m := errorJSON(sdk.ErrAnonymousLimited); m["code"] != "ANONYMOUS_LIMITED" {
		t.Fatalf("ANONYMOUS_LIMITED 映射被破坏: %v", m["code"])
	}
}

// 红果 App 详情接口 110001 是验签前短路的源站封锁：必须映射成明确错误码，
// 不能继续落 UNKNOWN；原始诊断文本要留在 message 里便于排查。
func TestErrorJSONSourceBlocked110001(t *testing.T) {
	base := &sdk.CodeError{Code: 110001, Message: "未知异常"}
	for _, tc := range []struct {
		name       string
		err        error
		code       string
		diagnostic string
	}{
		{"direct", base, "SOURCE_BLOCKED", ""},
		{"wrapped", fmt.Errorf("getSeries: %w", base), "SOURCE_BLOCKED", ""},
		{"with diagnostic", withDiagnostic(base, "v5: down"), "SOURCE_BLOCKED", "v5: down"},
		// 取消优先级最高：包装 110001 时也不能吞掉 context.Canceled。
		{"cancelled wins", fmt.Errorf("cancel: %w: %w", context.Canceled, base), "CANCELLED", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := errorJSON(tc.err)
			if m["code"] != tc.code {
				t.Fatalf("code = %v, want %s", m["code"], tc.code)
			}
			if tc.code == "SOURCE_BLOCKED" && m["retryable"] != false {
				t.Fatalf("retryable = %v, want false", m["retryable"])
			}
			if got, _ := m["diagnostic"].(string); got != tc.diagnostic {
				t.Fatalf("diagnostic = %q, want %q", got, tc.diagnostic)
			}
			msg, _ := m["message"].(string)
			if !strings.Contains(msg, "openhongguo: 未知异常 (code 110001, unknown)") {
				t.Fatalf("message 应保留原始诊断文本: %q", msg)
			}
		})
	}
}

// 除 110001 外，既有错误码映射与重试契约必须零变化。
func TestErrorJSONNon110001Unchanged(t *testing.T) {
	for _, tc := range []struct {
		name      string
		err       error
		code      string
		retryable bool
	}{
		{"rate limited", fmt.Errorf("list: %w", sdk.ErrRateLimited), "RATE_LIMITED", true},
		{"anonymous limited", sdk.ErrAnonymousLimited, "ANONYMOUS_LIMITED", false},
		{"other business code", &sdk.CodeError{Code: 101115, Message: "gone"}, "UNKNOWN", false},
		{"plain error", errors.New("boom"), "UNKNOWN", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := errorJSON(tc.err)
			if m["code"] != tc.code || m["retryable"] != tc.retryable {
				t.Fatalf("errorJSON(%v) = %v, want code=%s retryable=%v", tc.err, m, tc.code, tc.retryable)
			}
			if msg, _ := m["message"].(string); msg != tc.err.Error() {
				t.Fatalf("message 应保持原样: got %q, want %q", msg, tc.err.Error())
			}
		})
	}
}

// 筛选组合合法但无结果时，SDK 返回 ErrContentUnavailable；桥接层必须收敛成
// 空页（items 为 []，不是 null），让筛选页走空态而不是错误页 + 自动重试。
func TestShortFilterPageOrEmpty(t *testing.T) {
	page, err := shortFilterPageOrEmpty(nil, sdk.ErrContentUnavailable)
	if err != nil {
		t.Fatalf("空结果不应报错: %v", err)
	}
	if page == nil || page.Items == nil || len(page.Items) != 0 || page.HasMore {
		t.Fatalf("空结果应为空页: %+v", page)
	}
	if _, err := shortFilterPageOrEmpty(nil, errFake); !errors.Is(err, errFake) {
		t.Fatalf("其它错误必须原样返回: %v", err)
	}
	normal := &model.ShortFilterPage{HasMore: true}
	got, err := shortFilterPageOrEmpty(normal, nil)
	if err != nil || got != normal {
		t.Fatalf("正常页应原样返回: page=%v err=%v", got, err)
	}
}

// 取流响应有三种外层（video_model / data[vid] / video_model_data[vid]），
// 解析必须都能定位到同一份模型，且 video_list 支持数组与对象 map。
func TestParsePlaybackOuterShapes(t *testing.T) {
	const ep = "7695629314057849880"
	inner := `{"video_id":"` + ep + `","video_list":[{"main_url":"https://v26-reading-videocdn302.qznovelvod.com/a.mp4","definition":"1080p","video_meta":{"width":1920,"height":1080,"codec_type":"h264","bitrate":1234}}]}`
	asMap := `{"video_id":"` + ep + `","video_list":{"1080p":{"main_url":"https://v26-reading-videocdn302.qznovelvod.com/a.mp4","definition":"1080p","video_meta":{"width":1920,"height":1080,"codec_type":"h264","bitrate":1234}}}}`
	quoted := strconv.Quote(inner)
	cases := map[string]string{
		"data.video_model":  `{"code":0,"data":{"video_model":` + quoted + `}}`,
		"data[vid]":         `{"code":0,"data":{"` + ep + `":{"video_model":` + quoted + `}}}`,
		"video_model_data":  `{"code":0,"data":{"video_model_data":{"` + ep + `":{"video_model":` + inner + `}}}}`,
		"video_list as map": `{"code":0,"data":{"video_model":` + strconv.Quote(asMap) + `}}`,
	}
	for name, raw := range cases {
		pb, err := sdk.ParsePlaybackJSON([]byte(raw), ep)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if len(pb.Streams) != 1 {
			t.Fatalf("%s: streams = %d, want 1", name, len(pb.Streams))
		}
		if !strings.Contains(pb.Streams[0].URL, "qznovelvod.com") {
			t.Fatalf("%s: url = %q", name, pb.Streams[0].URL)
		}
	}
}

type fakeError struct{}

func (fakeError) Error() string { return "fake" }

var errFake = fakeError{}

// mustCreateClient 用临时设备档案创建一个真实客户端（不发起网络请求）。
func mustCreateClient(t *testing.T) int32 {
	t.Helper()
	out := New(filepath.Join(t.TempDir(), "device.json"), "")
	env := decode(t, out)
	if env.Error != nil {
		t.Fatalf("New 失败: %v", env.Error)
	}
	m, ok := env.Result.(map[string]any)
	if !ok {
		t.Fatalf("New 结果不是对象: %v", env.Result)
	}
	f, _ := m["handle"].(float64)
	return int32(f)
}

func decode(t *testing.T, out string) envelope {
	t.Helper()
	var env envelope
	if err := json.Unmarshal([]byte(out), &env); err != nil {
		t.Fatalf("响应不是合法 JSON: %v", err)
	}
	return env
}

func TestAllStreamsBytevc2(t *testing.T) {
	// 全 bytevc2（含 bvc2 变体、大小写/空白容忍）→ 触发编码协商降档。
	all := &model.Playback{Streams: []model.Stream{
		{Codec: "bytevc2"}, {Codec: " BVC2 "},
	}}
	if !allStreamsBytevc2(all) {
		t.Fatal("全 bytevc2 未识别")
	}
	// 混编码（bytevc1 可播）→ 不降档；空/无流 → 不降档。
	mixed := &model.Playback{Streams: []model.Stream{
		{Codec: "bytevc1"}, {Codec: "bytevc2"},
	}}
	if allStreamsBytevc2(mixed) {
		t.Fatal("混编码误判为全 bytevc2")
	}
	if allStreamsBytevc2(&model.Playback{}) || allStreamsBytevc2(nil) {
		t.Fatal("空模型误判")
	}
}
