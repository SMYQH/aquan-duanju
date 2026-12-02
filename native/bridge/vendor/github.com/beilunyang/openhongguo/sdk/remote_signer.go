package sdk

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
)

// 本文件是本地补丁 P13（见 .trellis/spec/backend/vendor-patches.md），
// 移植自 beilunyang/openhongguo @ cac5dbc 的 sdk/remote_signer.go。
// go mod vendor 会覆盖本文件，升级后需从上游重新拷贝。

// signatureHeaders 是签名服务负责生成的请求头，全部小写，和 SDK 一致。
var signatureHeaders = []string{"x-gorgon", "x-medusa", "x-helios", "x-khronos", "x-argus", "x-ladon"}

// remoteSigner 包住 Transport：带签名头的请求发出前，交给 openhongguo-signer
// 重新签名（见 Options.SignerURL）。签名服务的请求也经过下层 Transport。
type remoteSigner struct {
	next Transport
}

func newRemoteSigner(next Transport) *remoteSigner {
	return &remoteSigner{next: next}
}

// 进程级 signer 配置：ConfigureRemoteSigner 可热更新，两层包装都读这里，
// 因此运行时切换无需重建 SDK 客户端。空 endpoint 表示关闭热备。
var (
	remoteSignerMu     sync.RWMutex
	remoteSignerURL    string
	remoteSignerToken  string
)

// ConfigureRemoteSigner 更新 signer 服务地址/token；endpoint 为空即关闭。
func ConfigureRemoteSigner(endpoint, token string) {
	remoteSignerMu.Lock()
	defer remoteSignerMu.Unlock()
	remoteSignerURL = strings.TrimRight(endpoint, "/")
	remoteSignerToken = token
}

func currentRemoteSigner() (string, string) {
	remoteSignerMu.RLock()
	defer remoteSignerMu.RUnlock()
	return remoteSignerURL, remoteSignerToken
}

// Do 为带签名头的请求重新签名，再交给下层 Transport 发送。签名失败时
// 不发送请求，返回的错误包含 ErrSignerUnavailable 和签名服务给出的原因。
func (t *remoteSigner) Do(ctx context.Context, req *Request) (*Response, error) {
	endpoint, _ := currentRemoteSigner()
	if endpoint != "" && req != nil && hasHeader(req.Headers, "x-medusa") {
		if err := t.sign(ctx, req, endpoint); err != nil {
			return nil, fmt.Errorf("%w: %v", ErrSignerUnavailable, err)
		}
	}
	return t.next.Do(ctx, req)
}

func (t *remoteSigner) sign(ctx context.Context, req *Request, endpoint string) error {
	var payload bytes.Buffer
	enc := json.NewEncoder(&payload)
	enc.SetEscapeHTML(false)
	in := map[string]string{"url": req.URL}
	if len(req.Body) > 0 {
		in["body_hex"] = hex.EncodeToString(req.Body)
	}
	if err := enc.Encode(in); err != nil {
		return err
	}
	headers := map[string]string{
		"Content-Type":    "application/json",
		"Accept-Encoding": "identity",
	}
	_, token := currentRemoteSigner()
	if token != "" {
		headers["X-Signer-Token"] = token
	}
	resp, err := t.next.Do(ctx, &Request{
		Method: "POST", URL: endpoint + "/feature-hash", Headers: headers, Body: payload.Bytes(),
	})
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("openhongguo-signer: %v", err)
	}
	if resp == nil {
		return errors.New("openhongguo-signer: no response")
	}
	if resp.StatusCode != 200 {
		var e struct {
			Error   string `json:"error"`
			Neptune string `json:"neptune"`
		}
		_ = json.Unmarshal(resp.Body, &e)
		switch {
		case e.Error == "":
			return fmt.Errorf("openhongguo-signer: HTTP %d", resp.StatusCode)
		case e.Neptune != "":
			return fmt.Errorf("%s (X-Neptune %s)", e.Error, e.Neptune)
		default:
			return errors.New(e.Error)
		}
	}
	var out struct {
		Headers map[string]string `json:"headers"`
	}
	if err := json.Unmarshal(resp.Body, &out); err != nil {
		return fmt.Errorf("openhongguo-signer: bad response: %v", err)
	}
	got := make(map[string]string, len(out.Headers))
	for k, v := range out.Headers {
		got[strings.ToLower(k)] = v
	}
	if got["x-medusa"] == "" {
		return errors.New("openhongguo-signer: no signature returned")
	}
	for name := range req.Headers {
		for _, h := range signatureHeaders {
			if strings.EqualFold(name, h) {
				delete(req.Headers, name)
			}
		}
	}
	for _, h := range signatureHeaders {
		if v := got[h]; v != "" {
			req.Headers[h] = v
		}
	}
	return nil
}

func hasHeader(headers map[string]string, name string) bool {
	for k := range headers {
		if strings.EqualFold(k, name) {
			return true
		}
	}
	return false
}
