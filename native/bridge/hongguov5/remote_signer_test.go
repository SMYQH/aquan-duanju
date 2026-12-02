package hongguov5

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

// 未配置时 resignViaService 必须是空操作（请求头逐字节不变）。
func TestResignViaServicePassthrough(t *testing.T) {
	ConfigureRemoteSigner("", "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })
	headers := map[string]string{"X-Medusa": "builtin", "X-Khronos": "123"}
	if err := resignViaService(context.Background(), "https://example.com/play", []byte("b"), headers); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if headers["X-Medusa"] != "builtin" || headers["X-Khronos"] != "123" {
		t.Fatalf("headers mutated when unconfigured: %+v", headers)
	}
}

// 无 X-Medusa 的请求（如 mssdk get_token）不经过 signer。
func TestResignViaServiceSkipsNonSignedRequest(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("signer must not be called for requests without X-Medusa")
	}))
	defer srv.Close()
	ConfigureRemoteSigner(srv.URL, "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })
	headers := map[string]string{"X-Khronos": "123"}
	if err := resignViaService(context.Background(), "https://example.com/token", nil, headers); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
}

// 配置后带 X-Medusa 的请求被重签，签名头被替换。
func TestResignViaServiceReplacesHeaders(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var in map[string]string
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
			t.Errorf("bad payload: %v", err)
		}
		if in["url"] == "" {
			t.Error("missing url in signer payload")
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"headers": map[string]string{
				"x-medusa": "from-signer", "x-argus": "new-argus",
			},
		})
	}))
	defer srv.Close()
	ConfigureRemoteSigner(srv.URL, "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })
	headers := map[string]string{
		"X-Medusa": "builtin", "X-Khronos": "123", "X-Gorgon": "old",
	}
	if err := resignViaService(context.Background(), "https://example.com/play", []byte("body"), headers); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if headers["x-medusa"] != "from-signer" || headers["x-argus"] != "new-argus" {
		t.Fatalf("signature headers not replaced: %+v", headers)
	}
	if _, ok := headers["X-Khronos"]; ok {
		t.Fatalf("old X-Khronos not removed: %+v", headers)
	}
	if _, ok := headers["X-Gorgon"]; ok {
		t.Fatalf("old X-Gorgon not removed: %+v", headers)
	}
}
