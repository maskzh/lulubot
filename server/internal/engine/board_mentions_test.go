package engine

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestParseBoardMentionsPrecisionAndBoundaries(t *testing.T) {
	caller := protocol.Bot{ID: "b-a", Name: "WorkerA", DisabledToolGroups: []string{}}
	bots := []protocol.Bot{
		caller,
		{ID: "b-code", Name: "Code", DisabledToolGroups: []string{}},
		{ID: "b-review", Name: "CodeReview", DisabledToolGroups: []string{}},
		{ID: "b-ops", Name: "Ops", DisabledToolGroups: []string{protocol.ToolGroupCollaboration}},
		{ID: "b-lead", Name: "Lulu", DisabledToolGroups: []string{}},
	}

	text := strings.Join([]string{
		"请 @CodeReview 先看下，不用找 @WorkerA 自己。",
		"邮箱 foo@Code.com 和标识 x@Code 不应匹配。",
		"行内代码 `@Code` 与代码块也不应匹配：",
		"```go",
		"// @Code @Lulu",
		"```",
		"@Ops 未开启协作也不应匹配。",
		"最后同步 @Lulu，再次提醒 @CodeReview。",
	}, "\n")

	got := parseBoardMentions(text, caller, bots)
	if len(got) != 2 || got[0].ID != "b-review" || got[1].ID != "b-lead" {
		t.Fatalf("精确 @Bot名 匹配结果不符，期望 [CodeReview, Lulu]，实际: %+v", got)
	}

	// 验证调用方关闭协作能力时不解析任何 @
	disabledCaller := protocol.Bot{ID: "b-a", Name: "WorkerA", DisabledToolGroups: []string{protocol.ToolGroupCollaboration}}
	if res := parseBoardMentions("@Lulu 你好", disabledCaller, bots); len(res) != 0 {
		t.Fatalf("调用方关闭协作时不应解析出任何 @: %+v", res)
	}

	// 验证短名后接字母/连字符时不误中，接中文标点/空格/行尾时正常匹配
	if res := parseBoardMentions("@Coder @Code-2 @Code_1", caller, bots); len(res) != 0 {
		t.Fatalf("短名后接标识符字符不应误中: %+v", res)
	}
	if res := parseBoardMentions("@Code，请处理", caller, bots); len(res) != 1 || res[0].ID != "b-code" {
		t.Fatalf("后接中文逗号应正常匹配 Code: %+v", res)
	}
}
