package hongguov5

// locsign_test.go — 只测「url/body → 签名头」的胶水层，不碰 Unicorn/cgo。
// 摘要核心用假实现注入，所以 CI 无 cgo、无官方 .so 也能跑。

import (
	"bytes"
	"net/url"
	"strings"
	"testing"
)

// fakeDigest 返回固定 16 字节摘要（digestForResolver 对官方输出的截断长度），
// 模拟官方核心的稳定输出。
func fakeDigest(payload []byte, mode int, seconds uint32) ([]byte, error) {
	out := make([]byte, 16)
	for i := range out {
		out[i] = byte(i*7 + mode)
	}
	return out, nil
}

func newTestSigner(t *testing.T) *LocalSigner {
	t.Helper()
	signer := &LocalSigner{
		params: map[string]string{
			"aid":           "8662",
			"cdid":          "cdid-test",
			"device_id":     "7000000000000000001",
			"iid":           "9000000000000000001",
			"channel":       "xiaomi_8662_64",
			"version_name":  "7.3.9.32",
			"os_version":    "16",
			"device_type":   "25053RT47C",
			"device_brand":  "Redmi",
			"app_name":      "novelread",
			"dragon_device_type": "phone",
		},
		materials: map[string][]byte{
			"signing_key":  bytes.Repeat([]byte{0x11}, 32),
			"exchange_key": bytes.Repeat([]byte{0x22}, 32),
		},
		image: map[string][]byte{
			"frame":         bytes.Repeat([]byte{0x33}, 16),
			"substitutions": bytes.Repeat([]byte{0x44}, 1024),
		},
		core: fakeDigest,
	}
	return signer
}

const testDetailURL = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/video_detail/v1/" +
	"?device_platform=android&os=android&ssmix=a&_rticket=1700000000123&ts=1700000000" +
	"&cdid=cdid-test&channel=xiaomi_8662_64&aid=8662&app_name=novelread" +
	"&version_code=73932&version_name=7.3.9.32&manifest_version_code=73932" +
	"&update_version_code=73932&device_type=25053RT47C&device_brand=Redmi" +
	"&os_version=16&os_api=36&host_abi=arm64-v8a&device_id=7000000000000000001" +
	"&iid=9000000000000000001"

func TestSignURLReturnsSignatureHeaders(t *testing.T) {
	signer := newTestSigner(t)
	headers, err := signer.SignURL(testDetailURL, []byte(`{"series_id":"1"}`))
	if err != nil {
		t.Fatalf("SignURL: %v", err)
	}
	for _, name := range signedHeaders {
		if headers[name] == "" {
			t.Fatalf("missing header %q in %v", name, headers)
		}
	}
	if len(headers) != len(signedHeaders) {
		t.Fatalf("unexpected extra headers: %v", headers)
	}
}

// x-khronos 必须跟着 query 的 _rticket 走：用本机时间会让它与请求的 ts 错位。
func TestSignURLUsesTicketFromQuery(t *testing.T) {
	signer := newTestSigner(t)
	headers, err := signer.SignURL(testDetailURL, nil)
	if err != nil {
		t.Fatalf("SignURL: %v", err)
	}
	if got, want := headers["x-khronos"], "1700000000"; got != want {
		t.Fatalf("x-khronos = %q, want %q", got, want)
	}
}

// X-Ladon 必须随请求推进，否则同一设备的连续请求会被判重放。
func TestSignURLAdvancesLadon(t *testing.T) {
	signer := newTestSigner(t)
	first := signer.ladon
	if _, err := signer.SignURL(testDetailURL, nil); err != nil {
		t.Fatalf("first sign: %v", err)
	}
	if signer.ladon == first {
		t.Fatalf("ladon did not advance: %d", signer.ladon)
	}
}

// 设备身份只能来自请求 query（否则会出现「A 设备签名、B 设备请求」）。
func TestSignURLTakesIdentityFromQuery(t *testing.T) {
	signer := newTestSigner(t)
	other := strings.Replace(testDetailURL,
		"device_id=7000000000000000001", "device_id=7000000000000009999", 1)
	headers, err := signer.SignURL(other, nil)
	if err != nil {
		t.Fatalf("SignURL: %v", err)
	}
	if headers["x-medusa"] == "" {
		t.Fatal("no x-medusa")
	}
	// 同一个 signer 连续签两个身份也不应报错：身份是逐请求决定的。
	if _, err := signer.SignURL(testDetailURL, nil); err != nil {
		t.Fatalf("SignURL back to original: %v", err)
	}
}

func TestSignURLRejectsBadInput(t *testing.T) {
	signer := newTestSigner(t)
	cases := []struct {
		name string
		url  string
	}{
		{"no-host", "/novel/player/video_detail/v1/?device_id=1&iid=2"},
		{"empty-query", "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/video_detail/v1/"},
	}
	for _, tc := range cases {
		if _, err := signer.SignURL(tc.url, nil); err == nil {
			t.Fatalf("%s: expected error", tc.name)
		}
	}
	// 请求与设备档案都没有 device_id/iid 时拒绝签名（否则会签出无身份请求）。
	bare := newTestSigner(t)
	bare.params = map[string]string{}
	u, _ := url.Parse(testDetailURL)
	query := u.Query()
	query.Del("device_id")
	query.Del("iid")
	u.RawQuery = query.Encode()
	if _, err := bare.SignURL(u.String(), nil); err == nil {
		t.Fatal("expected identity-missing error")
	}
	// 档案里有身份时，query 缺省可以兜底（与 openhongguo-signer 一致）。
	if _, err := signer.SignURL(u.String(), nil); err != nil {
		t.Fatalf("fallback identity: %v", err)
	}
}

// 会话令牌默认随签名下发：详情/弹幕对不带令牌的签名回 200 空 body。
func TestLocalSignerTokenDefaultsToSession(t *testing.T) {
	cases := []struct {
		env  string
		want string
	}{
		{"", "tok-123"},
		{"1", "tok-123"},
		{"0", ""},
	}
	for _, tc := range cases {
		t.Setenv("HONGGUO_LOCAL_SIGNER_SESSION", tc.env)
		if got := localSignerToken("tok-123"); got != tc.want {
			t.Fatalf("env=%q: localSignerToken = %q, want %q", tc.env, got, tc.want)
		}
	}
}

// body 必须原样参与摘要：同一 URL、不同 body 不能得到同一个签名。
func TestSignURLDependsOnBody(t *testing.T) {
	signer := newTestSigner(t)
	a, err := signer.SignURL(testDetailURL, []byte(`{"a":1}`))
	if err != nil {
		t.Fatalf("SignURL a: %v", err)
	}
	b, err := signer.SignURL(testDetailURL, []byte(`{"a":2}`))
	if err != nil {
		t.Fatalf("SignURL b: %v", err)
	}
	if a["x-medusa"] == b["x-medusa"] {
		t.Fatal("x-medusa identical for different bodies")
	}
}
