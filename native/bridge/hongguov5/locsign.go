package hongguov5

// locsign.go — 本地签名器：给**任意**请求出全套 V5 签名头。
//
// 为什么需要：播放走 v5-native 时本来就用官方 .so 出真签名（field21=369），
// 但 SDK 里的详情/弹幕接口仍由纯 Go 的旧代际签名器签（field21=312），
// 服务端自 2026-12-03 起对这批请求回 code 110001。这里把「官方 .so 签名」
// 抽成进程内能力，供 bridge 的 loopback /feature-hash 服务转调，
// 使所有带 x-medusa 的请求都能换成真签名，而请求构造层一行不改。
//
// 与 resolver.go 的分工：resolver 负责「取播放模型」（含 mssdk 会话与播放
// 配额），本文件只签名、不发业务请求，因此不消耗播放配额的语义与 warmup 一致。

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

// LocalSigner 是进程内签名器。初始化需要设备档案 + 官方素材 + 摘要引擎 +
// mssdk 会话，这四样都在 NewLocalSigner 里就绪，之后每次签名只跑一次摘要。
//
// 并发：Unicorn 引擎不可并发模拟（见 digestcore.go 与 resolver.go 的 coreMu），
// 且 X-Ladon 需要单调推进，所以 SignURL 用一把锁串行整个签名。
type LocalSigner struct {
	mu        sync.Mutex
	params    map[string]string
	cookies   map[string]string
	materials map[string][]byte
	image     map[string][]byte
	core      digestFunc
	// token 是 mssdk 会话令牌（medusa 字段 16；同时决定字段 24 的 tk）。
	// 2026-12-18 实测：详情（video_detail）与弹幕（commentapi）对不带令牌
	// 的签名返回 HTTP 200 + 空 body，必须带令牌；见 localSignerToken。
	token string
	ladon uint32
}

// signedHeaders 是签名器负责的请求头（小写）。调用方只替换这 6 个，
// User-Agent / Cookie / x-ss-stub 等仍由原请求携带，避免身份错配。
var signedHeaders = []string{"x-gorgon", "x-medusa", "x-helios", "x-khronos", "x-argus", "x-ladon"}

// NewLocalSigner 准备签名器。dataDir 与 Resolve 用的是同一个目录
// （核心侧 v5DataDir: 设备档案同级的 hongguo-v5/）。
//
// 无 cgo、素材缺失或被 HONGGUO_V5_NATIVE=0 关闭时返回 ErrNativeUnavailable，
// 调用方据此静默降级为「不启用本地签名」。
func NewLocalSigner(dataDir string) (*LocalSigner, error) {
	if os.Getenv("HONGGUO_V5_NATIVE") == "0" {
		return nil, ErrNativeUnavailable
	}
	if strings.TrimSpace(dataDir) == "" {
		return nil, fmt.Errorf("%w: datadir-missing", ErrProtocol)
	}
	abs, err := filepath.Abs(dataDir)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(abs, 0o755); err != nil {
		return nil, err
	}
	ent := cryptoEntropy()
	state, err := ensureDevice(abs, ent)
	if err != nil {
		return nil, fmt.Errorf("%w: register: %v", ErrProtocol, err)
	}
	assets, err := loadAssets(abs, true)
	if err != nil {
		return nil, fmt.Errorf("%w: assets: %v", ErrProtocol, err)
	}
	signingKey, exchangeKey, err := decodeAppConfig(assets["sdk-app-config.encoded"])
	if err != nil {
		return nil, fmt.Errorf("%w: config: %v", ErrProtocol, err)
	}
	image, unavailable, err := readSDKImage(assets["libmetasec_ml.so"])
	if err != nil {
		return nil, err
	}
	materials := map[string][]byte{
		"signing_key":  signingKey,
		"exchange_key": exchangeKey,
	}
	engine, err := acquireDigestCore(assets["libmetasec_ml.so"])
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrNativeUnavailable, err)
	}
	core := digestForResolver(engine)
	session, err := ensureSession(abs, state.Params, state.Cookies,
		materials, image, unavailable, core, ent)
	if err != nil {
		return nil, fmt.Errorf("%w: exchange: %v", ErrProtocol, err)
	}
	signer := &LocalSigner{
		params:    state.Params,
		cookies:   state.Cookies,
		materials: materials,
		image:     image,
		core:      core,
		token:     localSignerToken(session.Token),
		ladon:     session.Ladon,
	}
	return signer, nil
}

// localSignerToken 决定签名是否带 mssdk 会话令牌。
//
// 默认带：2026-12-18 实测详情/弹幕接口对不带令牌的 medusa 签名回 200 空 body，
// SDK 会把它映射成 ANONYMOUS_LIMITED。HONGGUO_LOCAL_SIGNER_SESSION=0 可关闭，
// 仅用于排查（旧行为），日常不要关。
func localSignerToken(sessionToken string) string {
	if os.Getenv("HONGGUO_LOCAL_SIGNER_SESSION") == "0" {
		return ""
	}
	return sessionToken
}

// SignURL 给一个真实请求出签名头：rawURL 是含 scheme/host/path/query 的完整
// 地址，body 是即将发出的原始请求体（GET 传 nil）。
//
// 关键约束（改动前务必读）：
//
//   - 签名对象是 **query 的原始字节**，不是完整 URL；因此这里直接把
//     u.RawQuery 交给 signPreparedV5，绝不重新编码/排序。
//   - 时间基准取 query 里的 _rticket：x-khronos 必须与 query 的 ts 一致，
//     用本机当前时间会与服务端看到的 ts 错位。
//   - 设备身份（device_id / iid / cdid / channel / version_name …）一律以请求
//     query 为准，只把设备档案当兜底。否则会出现「用 A 设备签名、发 B 设备
//     请求」，服务端会按身份不符拒掉。
func (s *LocalSigner) SignURL(rawURL string, body []byte) (map[string]string, error) {
	u, err := url.Parse(rawURL)
	if err != nil || u.Host == "" || u.Scheme == "" {
		return nil, fmt.Errorf("%w: bad-url", ErrProtocol)
	}
	if s == nil {
		return nil, ErrNativeUnavailable
	}
	query := u.RawQuery
	if strings.TrimSpace(query) == "" {
		return nil, fmt.Errorf("%w: empty-query", ErrProtocol)
	}
	values, err := url.ParseQuery(query)
	if err != nil {
		return nil, fmt.Errorf("%w: bad-query", ErrProtocol)
	}
	milliseconds := timeNowMS()
	if raw := values.Get("_rticket"); raw != "" {
		if parsed, perr := strconv.ParseInt(raw, 10, 64); perr == nil && parsed > 0 {
			milliseconds = parsed
		}
	}
	params := make(map[string]string, len(s.params)+len(values))
	for k, v := range s.params {
		params[k] = v
	}
	for k, list := range values {
		if len(list) > 0 {
			params[k] = list[0]
		}
	}
	// 这两个是签名票据本身，不是设备参数：交给 x-khronos / 内部时间基准。
	delete(params, "_rticket")
	delete(params, "ts")
	if params["device_id"] == "" || params["iid"] == "" {
		return nil, fmt.Errorf("%w: identity-missing", ErrProtocol)
	}

	origin := u.Scheme + "://" + u.Host
	ent := cryptoEntropy()

	s.mu.Lock()
	defer s.mu.Unlock()
	request, nextLadon, err := signPreparedV5(params, s.cookies, []byte(query), body,
		milliseconds, s.materials, s.image, s.core, s.token, s.ladon,
		origin, u.Path, false, ent)
	if err != nil {
		return nil, err
	}
	s.ladon = nextLadon

	out := make(map[string]string, len(signedHeaders))
	for _, name := range signedHeaders {
		if value := lookupHeader(request.Headers, name); value != "" {
			out[name] = value
		}
	}
	if out["x-medusa"] == "" {
		return nil, fmt.Errorf("%w: no-medusa", ErrProtocol)
	}
	return out, nil
}

// lookupHeader 大小写不敏感地取头：signPreparedV5 用的是 X-Medusa 这种写法。
func lookupHeader(headers map[string]string, name string) string {
	if value := headers[name]; value != "" {
		return value
	}
	for key, value := range headers {
		if strings.EqualFold(key, name) {
			return value
		}
	}
	return ""
}
