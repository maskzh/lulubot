package protocol

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestGeneratedContentMetaDecodeCompatAndOpenKind(t *testing.T) {
	// 旧 meta 缺少 kind 按 web 处理
	var legacy GeneratedContentMeta
	if err := json.Unmarshal([]byte(`{"id":"old","title":"旧网页","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10,"width":12,"durationMs":3000}]}`), &legacy); err != nil {
		t.Fatalf("解析旧 meta 失败: %v", err)
	}
	if legacy.Kind != GeneratedContentKindWeb || len(legacy.Versions) != 1 || legacy.Versions[0].DurationMs == nil || *legacy.Versions[0].DurationMs != 3000 {
		t.Fatalf("旧 meta 兼容字段不符: %+v", legacy)
	}

	// 未知 kind 原样保留，解码不报错
	var unknown GeneratedContentMeta
	if err := json.Unmarshal([]byte(`{"id":"x","kind":"model-3d","title":"模型","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}`), &unknown); err != nil {
		t.Fatalf("未知 kind 不应解码失败: %v", err)
	}
	if unknown.Kind != "model-3d" {
		t.Fatalf("未知 kind 应保留: %q", unknown.Kind)
	}

	// kind 校验只做安全约束（开放字符串），不限定三种已知类型
	for _, valid := range []string{"web", "image", "video", "custom-doc", "a1"} {
		if !IsValidGeneratedContentKind(valid) {
			t.Fatalf("合法 kind 不应被拒绝: %q", valid)
		}
	}
	for _, invalid := range []string{"", "Upper", "-dash", "bad kind", "a/b", strings.Repeat("a", generatedContentKindMaxLength+1)} {
		if IsValidGeneratedContentKind(invalid) {
			t.Fatalf("非法 kind 应被拒绝: %q", invalid)
		}
	}
}

func TestEngineSnapshotGeneratedContentsUnifiedWithLegacyDecode(t *testing.T) {
	snap := EngineSnapshot{
		GeneratedContents: []GeneratedContentMeta{{
			ID: "c1", Kind: GeneratedContentKindImage, Title: "图片", CurrentVersion: 1,
			Versions: []GeneratedContentVersion{{Version: 1, EntryFile: "content.png", FileCount: 1, TotalBytes: 3}},
		}},
	}
	raw, err := json.Marshal(snap)
	if err != nil {
		t.Fatalf("编码快照失败: %v", err)
	}
	if !strings.Contains(string(raw), `"generatedContents":`) || strings.Contains(string(raw), `"artifacts":`) {
		t.Fatalf("新快照只应输出 generatedContents 字段: %s", raw)
	}

	// 旧快照字段 artifacts 在边界解码到 GeneratedContents（旧 meta 缺 kind 回退 web）
	var decoded EngineSnapshot
	legacy := `{"generatedContents":[],"artifacts":[{"id":"old","title":"旧","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}]}`
	if err := json.Unmarshal([]byte(legacy), &decoded); err != nil {
		t.Fatalf("旧快照兼容解码失败: %v", err)
	}
	if len(decoded.GeneratedContents) != 1 || decoded.GeneratedContents[0].ID != "old" || decoded.GeneratedContents[0].Kind != GeneratedContentKindWeb {
		t.Fatalf("旧快照 artifacts 应解码到 generatedContents: %+v", decoded.GeneratedContents)
	}
	if !IsKnownEventName(EventGeneratedContents) {
		t.Fatal("generatedContents 应为已知事件")
	}
}
