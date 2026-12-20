package protocol

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestGeneratedContentMetaOpenKind(t *testing.T) {
	// 缺少 kind 不再默认补 web，按空值保留
	var missingKind GeneratedContentMeta
	if err := json.Unmarshal([]byte(`{"id":"old","title":"旧网页","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10,"width":12,"durationMs":3000}]}`), &missingKind); err != nil {
		t.Fatalf("解析 meta 失败: %v", err)
	}
	if missingKind.Kind != "" || len(missingKind.Versions) != 1 || missingKind.Versions[0].DurationMs == nil || *missingKind.Versions[0].DurationMs != 3000 {
		t.Fatalf("缺 kind meta 字段不符: %+v", missingKind)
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

func TestEngineSnapshotGeneratedContentsUnified(t *testing.T) {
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

	// 旧快照字段 artifacts 不再被识别为生成内容
	var decoded EngineSnapshot
	legacy := `{"generatedContents":[],"artifacts":[{"id":"old","title":"旧","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}]}`
	if err := json.Unmarshal([]byte(legacy), &decoded); err != nil {
		t.Fatalf("解码快照失败: %v", err)
	}
	if len(decoded.GeneratedContents) != 0 {
		t.Fatalf("旧快照 artifacts 字段不应再被解码: %+v", decoded.GeneratedContents)
	}
	if !IsKnownEventName(EventGeneratedContents) {
		t.Fatal("generatedContents 应为已知事件")
	}
}
