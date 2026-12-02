package sdk

import (
	"testing"

	"github.com/beilunyang/openhongguo/internal/protocol"
)

// 本地补丁 P14（编码协商）：codec_type 作为 Extra 追加在 query 末尾，
// 且 v5ShapePairs 的返回值整体参与签名（Sign 的输入），故不需要改签名器。
func TestV5ShapeExtraEntersSignedQuery(t *testing.T) {
	shape := V5ShapeSinglePOST()
	shape.Extra = [][2]string{{"codec_type", "1"}}
	var id protocol.SearchIdentity
	pairs := v5ShapePairs(id, "12345", shape)
	if len(pairs) == 0 {
		t.Fatal("empty pairs")
	}
	last := pairs[len(pairs)-1]
	if last[0] != "codec_type" || last[1] != "1" {
		t.Fatalf("codec_type not appended at end: last=%v", last)
	}
	// 不允许重复追加同名参数（签名串必须唯一确定）。
	seen := 0
	for _, p := range pairs {
		if p[0] == "codec_type" {
			seen++
		}
	}
	if seen != 1 {
		t.Fatalf("codec_type appears %d times", seen)
	}
}
