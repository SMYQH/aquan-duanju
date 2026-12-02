package sdk

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

// fakeTransport 记录最后一次请求，返回可配置的响应。
type fakeTransport struct {
	lastReq *Request
	resp    *Response
}

func (f *fakeTransport) Do(_ context.Context, req *Request) (*Response, error) {
	f.lastReq = req
	if f.resp != nil {
		return f.resp, nil
	}
	return &Response{StatusCode: 200, Body: []byte("{}")}, nil
}

// 未配置 signer 时，wrapper 必须逐字节透传请求（不增删头、不改 URL/Body）。
func TestRemoteSignerPassthroughWhenUnconfigured(t *testing.T) {
	ConfigureRemoteSigner("", "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })
	next := &fakeTransport{}
	w := newRemoteSigner(next)
	req := &Request{
		Method: "POST", URL: "https://example.com/play?a=1",
		Headers: map[string]string{"x-medusa": "builtin", "X-Khronos": "123"},
		Body:    []byte("body"),
	}
	resp, err := w.Do(context.Background(), req)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if resp == nil || resp.StatusCode != 200 {
		t.Fatalf("unexpected response: %+v", resp)
	}
	if next.lastReq != req {
		t.Fatal("request not passed to next transport")
	}
	if next.lastReq.Headers["x-medusa"] != "builtin" || next.lastReq.Headers["X-Khronos"] != "123" {
		t.Fatalf("headers mutated when unconfigured: %+v", next.lastReq.Headers)
	}
}

// 配置 signer 后，带 x-medusa 的请求必须先经 signer 重签，头被替换。
func TestRemoteSignerResignsWhenConfigured(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/feature-hash" {
			t.Errorf("unexpected signer path: %s", r.URL.Path)
		}
		var in map[string]string
		if err := json.NewDecoder(r.Body).Decode(&in); err != nil {
			t.Errorf("bad signer payload: %v", err)
		}
		if in["url"] == "" {
			t.Error("signer payload missing url")
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"headers": map[string]string{
				"x-medusa": "from-signer", "x-helios": "new-helios",
			},
		})
	}))
	defer srv.Close()
	ConfigureRemoteSigner(srv.URL, "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })

	// 用真实 http transport 充当底层，signer 请求与播放请求都由它发出。
	real := &httpTransport{}
	w := newRemoteSigner(real)
	req := &Request{
		Method: "POST", URL: "https://example.invalid/play?a=1",
		Headers: map[string]string{"x-medusa": "builtin", "X-Khronos": "123"},
		Body:    []byte("body"),
	}
	// 播放请求会失败（example.invalid 不可达），但头替换发生在发送前；
	// 这里用 signer 调用后的错误判断路径确实走到了 signer。
	_, err := w.Do(context.Background(), req)
	if err == nil {
		t.Fatal("expected transport error for unreachable play URL")
	}
	if req.Headers["x-medusa"] != "from-signer" {
		t.Fatalf("x-medusa not replaced: %+v", req.Headers)
	}
	if req.Headers["x-helios"] != "new-helios" {
		t.Fatalf("x-helios not added: %+v", req.Headers)
	}
	if _, ok := req.Headers["X-Khronos"]; ok {
		t.Fatalf("old signature header X-Khronos not removed: %+v", req.Headers)
	}
}

// httpTransport 用 net/http 实现 SDK Transport，仅用于单测。
type httpTransport struct{}

func (httpTransport) Do(ctx context.Context, req *Request) (*Response, error) {
	r, err := http.NewRequestWithContext(ctx, req.Method, req.URL, bytes.NewReader(req.Body))
	if err != nil {
		return nil, err
	}
	for k, v := range req.Headers {
		r.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return &Response{StatusCode: resp.StatusCode, Body: data}, nil
}

// signer 服务不可用（HTTP 500）时必须返回 ErrSignerUnavailable，不得静默放行。
func TestRemoteSignerFailureIsSignerUnavailable(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"error":"signer down"}`))
	}))
	defer srv.Close()
	ConfigureRemoteSigner(srv.URL, "")
	t.Cleanup(func() { ConfigureRemoteSigner("", "") })

	next := &fakeTransport{}
	w := newRemoteSigner(next)
	req := &Request{Headers: map[string]string{"x-medusa": "builtin"}, URL: "https://example.com/play"}
	_, err := w.Do(context.Background(), req)
	if !errors.Is(err, ErrSignerUnavailable) {
		t.Fatalf("expected ErrSignerUnavailable, got %v", err)
	}
	// next 收到的只能是 signer 的 /feature-hash 请求，绝不能是播放请求。
	if next.lastReq != nil && next.lastReq.URL != srv.URL+"/feature-hash" {
		t.Fatalf("play request must not be sent when signer fails; got %s", next.lastReq.URL)
	}
}
