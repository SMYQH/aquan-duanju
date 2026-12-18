package sign

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
)

// PlaybackV5Signer 保存客户端生命周期内稳定的进程信息；签名时只读取，可并发使用。
type PlaybackV5Signer struct {
	started int64
	nonce   string
}

// NewPlaybackV5Signer 创建一个签名器；started 与 nonce 在客户端生命周期内
// 保持不变，所以每个客户端只创建一次。
func NewPlaybackV5Signer(nowMillis int64) *PlaybackV5Signer {
	var nonce [18]byte
	_, _ = rand.Read(nonce[:])
	return &PlaybackV5Signer{started: nowMillis, nonce: base64.RawURLEncoding.EncodeToString(nonce[:])}
}

// Sign 对实际发送的 gzip 请求体签名。查询串不添加 ts，选择分支时只调整 _rticket。
// pairs 里已有 _rticket 时就地填写（保持客户端的参数顺序），否则追加在末尾。
func (s *PlaybackV5Signer) Sign(pairs [][2]string, nowMillis int64, body []byte, entropy *Entropy) (string, map[string]string, error) {
	ts := uint32(nowMillis / 1000)
	bodyMD5 := [16]byte{}
	if body != nil {
		bodyMD5 = md5Raw(body)
	}
	withTicket := append([][2]string(nil), pairs...)
	slot := -1
	for i, kv := range withTicket {
		if kv[0] == "_rticket" {
			slot = i
			break
		}
	}
	if slot < 0 {
		withTicket = append(withTicket, [2]string{"_rticket", ""})
		slot = len(withTicket) - 1
	}
	for offset := int64(0); offset < 1024; offset++ {
		ticket := nowMillis + offset
		withTicket[slot][1] = strconv.FormatInt(ticket, 10)
		query := encodeQuery(withTicket)
		queryHash := sm3Sum([]byte(query))
		// v04.10.03 的 medusa 字段 13 由请求哈希选 16 个变体之一；本包只实现其中
		// 两个，逐毫秒步进 _rticket 直到命中支持的分支（与官方客户端一致）。
		digest, ok := f13V5(queryHash, bodyMD5, ts)
		if !ok {
			continue
		}
		ent := Entropy{}
		if entropy == nil {
			ent = drawEntropy(ticket)
		} else {
			ent = *entropy
		}
		headers := map[string]string{
			"x-khronos": strconv.FormatUint(uint64(ts), 10),
			"x-helios":  playbackV5Helios(ts, ent.HeliosRandom),
			"x-medusa":  s.medusa(query, queryHash, digest, ts, ticket, ent),
		}
		if body != nil {
			headers["Content-Type"] = "application/json; charset=utf-8"
			headers["x-ss-stub"] = strings.ToUpper(hex.EncodeToString(bodyMD5[:]))
		}
		return query, headers, nil
	}
	return "", nil, fmt.Errorf("playback V5 signing branch unavailable")
}

// medusa 组装 v04.10.03 的 x-medusa。2026-12-18 起服务端要求完整设备信封：
// 36 字段 device block（含 f5/f16 设备令牌、f16-21 浮点内存位、进程启动时间）、
// env 的 launch/pid/时钟子消息与计数器块；旧版 14 字段信封一律回 200+空体。
// 结构对齐 hongguoTV-fyworld 12-03 基线 / 上游 N3urda 69f219e。
func (s *PlaybackV5Signer) medusa(query string, queryHash [32]byte, digest [20]byte, ts uint32, nowMillis int64, entropy Entropy) string {
	deviceID := queryValue(query, "device_id")
	version := queryValue(query, "version_name")
	channel := queryValue(query, "channel")
	brand := queryValue(query, "device_brand")
	if brand == "" {
		brand = "HONOR"
	}
	deviceType := queryValue(query, "device_type")
	osVersion := queryValue(query, "os_version")
	// 设备令牌：上游为「A + 24 字符 process nonce」共 25 位，f5 与 f16 同值。
	deviceToken := "A" + s.nonce
	if len(deviceToken) > 25 {
		deviceToken = deviceToken[:25]
	}
	flags := make([]byte, 8)
	envLaunch := int64(100 + entropy.MessageRandom%21)
	envPid := int64(10001 + entropy.Random%2000)
	deviceInfo := concat(
		protoSInt(1, 1), protoSInt(2, 2), protoString(3, appID), protoString(4, deviceID),
		protoString(5, deviceToken), protoString(6, "!noperm!"),
		protoSInt(7, -888888), protoSInt(8, -888888), protoSInt(9, 3), protoSInt(10, -888888),
		protoString(11, "!notset!"), protoString(12, "Asia/Shanghai,8"), protoString(13, "zh_CN"), protoSInt(14, 4),
		protoFloat(16, 0), protoFloat(17, 0), protoFloat(18, 0),
		protoFloat(19, 0), protoFloat(20, 0), protoFloat(21, 0),
		protoString(22, osVersion), protoSInt(23, 41), protoSInt(24, 36),
		protoSInt(25, s.started), protoSInt(26, s.started),
		protoSInt(27, s.started), protoSInt(28, nowMillis),
		protoSInt(29, -1), protoString(30, deviceType), protoString(31, brand),
		protoString(32, deviceType), protoString(33, deviceType),
		protoString(34, brand), protoString(35, brand), protoString(36, brand), protoSInt(38, 31),
	)
	env := concat(
		protoSInt(1, envLaunch), protoSInt(2, 247235599), protoSInt(3, 247235596),
		protoSInt(5, 7), protoString(6, "v04.10.03.04-bugfix"), protoSInt(7, envPid),
		protoString(8, channel),
		protoBytes(12, deviceInfo),
		protoBytes(13, concat(protoSInt(1, int64(ts)), protoSInt(2, -2), protoSInt(4, 200))),
		protoString(14, version),
	)
	message := concat(
		protoBytes(1, playbackV5Magic), protoSInt(2, 5), protoSInt(3, int64(entropy.MessageRandom)),
		protoString(4, appID), protoString(5, deviceID), protoString(6, playbackV5License),
		protoString(7, version), protoString(8, "v04.10.03-ml-android"), protoSInt(9, 0x040a0300),
		protoBytes(10, flags), protoSInt(12, int64(ts)), protoBytes(13, digest[:]),
		protoBytes(14, queryHash[:6]),
		protoBytes(15, concat(protoSInt(1, 305), protoSInt(2, 4), protoSInt(3, 694367), protoSInt(5, 1621072674))),
		protoString(16, deviceToken),
		protoSInt(17, int64(ts)), protoString(20, "none"), protoSInt(21, int64(v5DeviceStatus())), protoBytes(23, env),
		protoString(24, `{"cmr":16777216,"cmr2":16777216,"un_h":11,"vpn":0,"kd":0,"dyn":"","do":1,"tk":true}`),
	)
	hash, mask := keyHash(playbackV5SignKey, entropy.Random)
	transformed := append(append([]byte{}, flags...), xmxor(message, hash[:])...)
	for i, j := 0, len(transformed)-1; i < j; i, j = i+1, j-1 {
		transformed[i], transformed[j] = transformed[j], transformed[i]
	}
	for i := range transformed {
		transformed[i] ^= mask[(^i)&3]
	}
	check := uint32(0x18000001) | uint32(queryHash[0]&63)<<14 | uint32(digest[0]&63)<<8
	packed := concat([]byte{0xca}, le32(entropy.PackedRandom), le32(check), transformed, []byte{byte(entropy.Random >> 16), byte(entropy.Random >> 24)})
	key := md5Raw(playbackV5SignKey[:16])
	iv := md5Raw(playbackV5SignKey[16:])
	encrypted := encryptPlaybackV5(packed, key[:], iv[:], ts)
	prefix := concat(le32(5), playbackV5Magic)
	for i := range prefix {
		prefix[i] ^= byte(ts >> (uint(i&3) * 8))
	}
	result := concat(prefix, []byte{byte(entropy.Random), byte(entropy.Random >> 8), 0, 1}, encrypted)
	return base64.StdEncoding.EncodeToString(result)
}

func playbackV5Helios(ts, random uint32) string {
	seed := md5Raw(append(le32(random), []byte(appID)...))
	ascii := []byte(hex.EncodeToString(seed[:]))
	words := make([]uint64, 4)
	for i := range words {
		words[i] = binary.LittleEndian.Uint64(ascii[i*8:])
	}
	table := diffuse(words)
	text := []byte(fmt.Sprintf("%d-%s-%s", ts, playbackV5License, appID))
	padding := byte(16 - len(text)%16)
	for range int(padding) {
		text = append(text, padding)
	}
	out := le32(random)
	for at := 0; at < len(text); at += 16 {
		a := binary.LittleEndian.Uint64(text[at:])
		b := binary.LittleEndian.Uint64(text[at+8:])
		for _, key := range table[:34] {
			b = key ^ (a + ror64(b, 8))
			a = b ^ ror64(a, 61)
		}
		var block [16]byte
		binary.LittleEndian.PutUint64(block[:8], a)
		binary.LittleEndian.PutUint64(block[8:], b)
		out = append(out, block[:]...)
	}
	return base64.StdEncoding.EncodeToString(out)
}
