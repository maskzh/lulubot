package protocol

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestArtifactMetaOpenKind(t *testing.T) {
	// 缺少 kind 不再默认补 web，按空值保留
	var missingKind ArtifactMeta
	if err := json.Unmarshal([]byte(`{"id":"old","title":"旧网页","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10,"width":12,"durationMs":3000}]}`), &missingKind); err != nil {
		t.Fatalf("解析 meta 失败: %v", err)
	}
	if missingKind.Kind != "" || len(missingKind.Versions) != 1 || missingKind.Versions[0].DurationMs == nil || *missingKind.Versions[0].DurationMs != 3000 {
		t.Fatalf("缺 kind meta 字段不符: %+v", missingKind)
	}

	// 未知 kind 原样保留，解码不报错
	var unknown ArtifactMeta
	if err := json.Unmarshal([]byte(`{"id":"x","kind":"model-3d","title":"模型","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}`), &unknown); err != nil {
		t.Fatalf("未知 kind 不应解码失败: %v", err)
	}
	if unknown.Kind != "model-3d" {
		t.Fatalf("未知 kind 应保留: %q", unknown.Kind)
	}

	// kind 校验只做安全约束（开放字符串），不限定三种已知类型
	for _, valid := range []string{"web", "image", "video", "custom-doc", "a1"} {
		if !IsValidArtifactKind(valid) {
			t.Fatalf("合法 kind 不应被拒绝: %q", valid)
		}
	}
	for _, invalid := range []string{"", "Upper", "-dash", "bad kind", "a/b", strings.Repeat("a", artifactKindMaxLength+1)} {
		if IsValidArtifactKind(invalid) {
			t.Fatalf("非法 kind 应被拒绝: %q", invalid)
		}
	}
}

func TestEngineSnapshotArtifactsUnified(t *testing.T) {
	snap := EngineSnapshot{
		Artifacts: []ArtifactMeta{{
			ID: "c1", Kind: ArtifactKindImage, Title: "图片", CurrentVersion: 1,
			Versions: []ArtifactVersion{{Version: 1, EntryFile: "content.png", FileCount: 1, TotalBytes: 3}},
		}},
	}
	raw, err := json.Marshal(snap)
	if err != nil {
		t.Fatalf("编码快照失败: %v", err)
	}
	if !strings.Contains(string(raw), `"artifacts":`) {
		t.Fatalf("新快照只应输出 artifacts 字段: %s", raw)
	}
	var decoded EngineSnapshot
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("解码快照失败: %v", err)
	}
	if len(decoded.Artifacts) != 1 || decoded.Artifacts[0].ID != "c1" {
		t.Fatalf("快照 artifacts 未往返保留: %+v", decoded.Artifacts)
	}
	if !IsKnownEventName(EventArtifacts) {
		t.Fatal("artifacts 应为已知事件")
	}
}
