package hongguov5

// remote_signer.go — 原生 v5 通道（v5-native）的签名服务热备。
// 与 vendor SDK 的 remoteSigner 等价，但作用于 hongguov5 自发 HTTP 请求：
// 当配置了 signer 服务且播放请求带 X-Medusa 头时，在发送前交给服务重签。

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// signerHeaders 是签名服务负责生成的请求头（小写）。
var signerHeaders = []string{"x-gorgon", "x-medusa", "x-helios", "x-khronos", "x-argus", "x-ladon"}

// ConfigureRemoteSigner 设置签名服务；endpoint 为空时清空（走内置签名）。
// token 仅在服务设置 SIGNER_TOKEN 时需要。
func ConfigureRemoteSigner(endpoint, token string) {
	remoteSignerURL = strings.TrimRight(endpoint, "/")
	remoteSignerToken = token
}

var (
	remoteSignerURL   string
	remoteSignerToken string
)

// resignViaService 在请求发出前调用签名服务覆盖签名头。
// 失败时返回错误（调用方据此拒绝发送，避免用坏签名打上游）。
func resignViaService(ctx context.Context, url string, body []byte, headers map[string]string) error {
	if remoteSignerURL == "" {
		return nil
	}
	// 没有 x-medusa 的请求（如 mssdk get_token）不重签。
	hasMedusa := false
	for k := range headers {
		if strings.EqualFold(k, "x-medusa") {
			hasMedusa = true
			break
		}
	}
	if !hasMedusa {
		return nil
	}

	payload := map[string]string{"url": url}
	if len(body) > 0 {
		payload["body_hex"] = hex.EncodeToString(body)
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(payload); err != nil {
		return err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		remoteSignerURL+"/feature-hash", bytes.NewReader(buf.Bytes()))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept-Encoding", "identity")
	if remoteSignerToken != "" {
		req.Header.Set("X-Signer-Token", remoteSignerToken)
	}

	// 签名服务通常是本机/内网地址：走直连 client，不继承 httpClient 的 Proxy:nil 会话语义。
	client := &http.Client{Transport: &http.Transport{Proxy: nil}}
	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("openhongguo-signer: %w", err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(data, &e)
		if e.Error != "" {
			return fmt.Errorf("openhongguo-signer: HTTP %d: %s", resp.StatusCode, e.Error)
		}
		return fmt.Errorf("openhongguo-signer: HTTP %d", resp.StatusCode)
	}
	var out struct {
		Headers map[string]string `json:"headers"`
	}
	if err := json.Unmarshal(data, &out); err != nil {
		return fmt.Errorf("openhongguo-signer: bad response: %w", err)
	}
	got := make(map[string]string, len(out.Headers))
	for k, v := range out.Headers {
		got[strings.ToLower(k)] = v
	}
	if got["x-medusa"] == "" {
		return errors.New("openhongguo-signer: no signature returned")
	}
	for name := range headers {
		for _, h := range signerHeaders {
			if strings.EqualFold(name, h) {
				delete(headers, name)
			}
		}
	}
	for _, h := range signerHeaders {
		if v := got[h]; v != "" {
			headers[h] = v
		}
	}
	return nil
}
