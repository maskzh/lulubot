package a2ui

import (
	"errors"
	"reflect"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func sampleValidComponents() []map[string]protocol.A2UIValue {
	return []map[string]protocol.A2UIValue{
		{
			"id":        protocol.A2UIString("root"),
			"component": protocol.A2UIString(ComponentColumn),
			"children":  protocol.A2UIArray(protocol.A2UIString("title"), protocol.A2UIString("picker"), protocol.A2UIString("submit")),
		},
		{
			"id":        protocol.A2UIString("title"),
			"component": protocol.A2UIString(ComponentText),
			"text":      protocol.A2UIString("确认发布"),
		},
		{
			"id":        protocol.A2UIString("picker"),
			"component": protocol.A2UIString(ComponentChoicePicker),
			"label":     protocol.A2UIString("目标环境"),
			"variant":   protocol.A2UIString("mutuallyExclusive"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/env")}),
			"options": protocol.A2UIArray(
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("预发"), "value": protocol.A2UIString("staging")}),
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("生产"), "value": protocol.A2UIString("prod")}),
			),
		},
		{
			"id":        protocol.A2UIString("submit"),
			"component": protocol.A2UIString(ComponentButton),
			"child":     protocol.A2UIString("submit_text"),
			"variant":   protocol.A2UIString("primary"),
			"action":    protocol.A2UIObject(map[string]protocol.A2UIValue{"event": protocol.A2UIObject(map[string]protocol.A2UIValue{"name": protocol.A2UIString("deploy")})}),
		},
		{
			"id":        protocol.A2UIString("submit_text"),
			"component": protocol.A2UIString(ComponentText),
			"text":      protocol.A2UIString("确认"),
		},
	}
}

func TestValidateSurface_ValidAndBasicComponents(t *testing.T) {
	if err := ValidateSurface(sampleValidComponents(), map[string]protocol.A2UIValue{
		"env": protocol.A2UIArray(protocol.A2UIString("staging")),
	}); err != nil {
		t.Fatalf("合法组件树应通过校验，实际报错：%v", err)
	}

	// 覆盖其余基础组件与扩展组件：Row/Card/TextField/CheckBox/Slider/DateTimeInput/Divider/Tabs/List/Icon/Image/Table/Chart
	full := []map[string]protocol.A2UIValue{
		{
			"id":        protocol.A2UIString("root"),
			"component": protocol.A2UIString(ComponentColumn),
			"children": protocol.A2UIArray(
				protocol.A2UIString("row"),
				protocol.A2UIString("card"),
				protocol.A2UIString("tabs"),
				protocol.A2UIString("list"),
				protocol.A2UIString("div"),
				protocol.A2UIString("table"),
				protocol.A2UIString("chart"),
			),
		},
		{
			"id":        protocol.A2UIString("row"),
			"component": protocol.A2UIString(ComponentRow),
			"children":  protocol.A2UIArray(protocol.A2UIString("icon"), protocol.A2UIString("img")),
		},
		{"id": protocol.A2UIString("icon"), "component": protocol.A2UIString(ComponentIcon), "name": protocol.A2UIString("check")},
		{"id": protocol.A2UIString("img"), "component": protocol.A2UIString(ComponentImage), "url": protocol.A2UIString("https://example.com/a.png")},
		{"id": protocol.A2UIString("card"), "component": protocol.A2UIString(ComponentCard), "child": protocol.A2UIString("form")},
		{
			"id":        protocol.A2UIString("form"),
			"component": protocol.A2UIString(ComponentColumn),
			"children": protocol.A2UIObject(map[string]protocol.A2UIValue{
				"explicitList": protocol.A2UIArray(
					protocol.A2UIString("tf"),
					protocol.A2UIString("cb"),
					protocol.A2UIString("sl"),
					protocol.A2UIString("dt"),
				),
			}),
		},
		{
			"id":        protocol.A2UIString("tf"),
			"component": protocol.A2UIString(ComponentTextField),
			"label":     protocol.A2UIString("备注"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/note")}),
		},
		{
			"id":        protocol.A2UIString("cb"),
			"component": protocol.A2UIString(ComponentCheckBox),
			"label":     protocol.A2UIString("确认"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/ok")}),
		},
		{
			"id":        protocol.A2UIString("sl"),
			"component": protocol.A2UIString(ComponentSlider),
			"value":     protocol.A2UIInt(50),
			"min":       protocol.A2UIInt(0),
			"max":       protocol.A2UIInt(100),
		},
		{
			"id":        protocol.A2UIString("dt"),
			"component": protocol.A2UIString(ComponentDateTimeInput),
			"value":     protocol.A2UIString("2026-12-15T10:00:00Z"),
		},
		{
			"id":        protocol.A2UIString("tabs"),
			"component": protocol.A2UIString(ComponentTabs),
			"tabs": protocol.A2UIArray(
				protocol.A2UIObject(map[string]protocol.A2UIValue{
					"title": protocol.A2UIString("概览"),
					"child": protocol.A2UIString("tab_text"),
				}),
			),
		},
		{"id": protocol.A2UIString("tab_text"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("详情")},
		{
			"id":        protocol.A2UIString("list"),
			"component": protocol.A2UIString(ComponentList),
			"children": protocol.A2UIObject(map[string]protocol.A2UIValue{
				"template": protocol.A2UIObject(map[string]protocol.A2UIValue{
					"componentId": protocol.A2UIString("list_item"),
					"dataBinding": protocol.A2UIString("/items"),
				}),
			}),
		},
		{"id": protocol.A2UIString("list_item"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/name")})},
		{"id": protocol.A2UIString("div"), "component": protocol.A2UIString(ComponentDivider), "axis": protocol.A2UIString("horizontal")},
		{
			"id":         protocol.A2UIString("table"),
			"@catalogId": protocol.A2UIString(extensionCatalogID),
			"component":  protocol.A2UIString(ComponentTable),
			"columns": protocol.A2UIArray(
				protocol.A2UIObject(map[string]protocol.A2UIValue{"key": protocol.A2UIString("svc"), "label": protocol.A2UIString("服务")}),
				protocol.A2UIObject(map[string]protocol.A2UIValue{"key": protocol.A2UIString("cnt"), "label": protocol.A2UIString("次数"), "align": protocol.A2UIString("end")}),
			),
			"rows": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/rows")}),
		},
		{
			"id":         protocol.A2UIString("chart"),
			"@catalogId": protocol.A2UIString(extensionCatalogID),
			"component":  protocol.A2UIString(ComponentChart),
			"type":       protocol.A2UIString("bar"),
			"title":      protocol.A2UIString("本周发布"),
			"chartData": protocol.A2UIArray(
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("周一"), "value": protocol.A2UIInt(3)}),
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("周二"), "value": protocol.A2UIFloat(4.5), "series": protocol.A2UIString("失败")}),
			),
		},
	}

	if err := ValidateSurface(full, nil); err != nil {
		t.Fatalf("全量组件树应通过校验，实际报错：%v", err)
	}
}

func TestValidateSurface_Errors(t *testing.T) {
	cases := []struct {
		name       string
		components []map[string]protocol.A2UIValue
	}{
		{
			name:       "空数组",
			components: nil,
		},
		{
			name: "缺少 root",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("only"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("hi")},
			},
		},
		{
			name: "重复 ID",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentColumn), "children": protocol.A2UIArray(protocol.A2UIString("dup"))},
				{"id": protocol.A2UIString("dup"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("a")},
				{"id": protocol.A2UIString("dup"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("b")},
			},
		},
		{
			name: "未知组件类型",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString("NonExistentWidget")},
			},
		},
		{
			name: "悬空子组件引用",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentColumn), "children": protocol.A2UIArray(protocol.A2UIString("missing"))},
			},
		},
		{
			name: "直接自环",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentColumn), "children": protocol.A2UIArray(protocol.A2UIString("root"))},
			},
		},
		{
			name: "间接循环引用",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentColumn), "children": protocol.A2UIArray(protocol.A2UIString("a"))},
				{"id": protocol.A2UIString("a"), "component": protocol.A2UIString(ComponentCard), "child": protocol.A2UIString("b")},
				{"id": protocol.A2UIString("b"), "component": protocol.A2UIString(ComponentRow), "children": protocol.A2UIArray(protocol.A2UIString("a"))},
			},
		},
		{
			name: "不支持的 Chart 类型",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentChart), "type": protocol.A2UIString("radar"), "chartData": protocol.A2UIArray()},
			},
		},
		{
			name: "缺少列的 Table",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentTable), "rows": protocol.A2UIArray()},
			},
		},
		{
			name: "Slider min 大于 max",
			components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentSlider), "value": protocol.A2UIInt(5), "min": protocol.A2UIInt(10), "max": protocol.A2UIInt(2)},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := ValidateSurface(tc.components, nil)
			if err == nil {
				t.Fatalf("用例 %q 预期校验失败，但返回 nil", tc.name)
			}
			var valErr *validationError
			if !errors.As(err, &valErr) {
				t.Fatalf("预期返回 *ValidationError，实际类型 %T: %v", err, err)
			}
		})
	}
}

func TestNormalizeBindings_AndPrepareComponents(t *testing.T) {
	components := []map[string]protocol.A2UIValue{
		{
			"id":        protocol.A2UIString("root"),
			"component": protocol.A2UIString(ComponentColumn),
			"children":  protocol.A2UIArray(protocol.A2UIString("note"), protocol.A2UIString("btn"), protocol.A2UIString("btn_text"), protocol.A2UIString("chart")),
		},
		{
			"id":        protocol.A2UIString("note"),
			"component": protocol.A2UIString(ComponentTextField),
			"label":     protocol.A2UIString("备注"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"path": protocol.A2UIString("/note")}),
			"meta":      protocol.A2UIObject(map[string]protocol.A2UIValue{"path": protocol.A2UIString("/keep"), "other": protocol.A2UIInt(1)}),
		},
		{
			"id":        protocol.A2UIString("btn"),
			"component": protocol.A2UIString(ComponentButton),
			"child":     protocol.A2UIString("btn_text"),
			"action":    protocol.A2UIObject(map[string]protocol.A2UIValue{"event": protocol.A2UIObject(map[string]protocol.A2UIValue{"name": protocol.A2UIString("ok")})}),
		},
		{
			"id":        protocol.A2UIString("btn_text"),
			"component": protocol.A2UIString(ComponentText),
			"text":      protocol.A2UIString("确定"),
		},
		{
			"id":        protocol.A2UIString("chart"),
			"component": protocol.A2UIString(ComponentChart),
			"type":      protocol.A2UIString("line"),
			"chartData": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/series")}),
		},
	}

	prepared := PrepareComponents(components)

	// 1. 单键 path 转为 @path，多键对象保持原样，原输入不被修改
	if got := prepared[1]["value"].Object["@path"].Str; got != "/note" {
		t.Fatalf("预期 @path=/note，实际 %#v", prepared[1]["value"])
	}
	if _, stillHasPath := components[1]["value"].Object["path"]; !stillHasPath {
		t.Fatalf("NormalizeBindings 不应原地修改入参")
	}
	if _, kept := prepared[1]["meta"].Object["path"]; !kept {
		t.Fatalf("多键对象中的 path 不应被改写")
	}

	// 2. Button 的 child 文字从父容器 children 去重
	rootChildren := prepared[0]["children"].Array
	if len(rootChildren) != 3 || rootChildren[0].Str != "note" || rootChildren[1].Str != "btn" || rootChildren[2].Str != "chart" {
		t.Fatalf("重复 child 应被去重，实际 children=%#v", rootChildren)
	}

	// 3. 扩展组件自动补上 @catalogId
	if got := prepared[4]["@catalogId"].Str; got != extensionCatalogID {
		t.Fatalf("Chart 应自动补全 @catalogId，实际 %q", got)
	}

	// 4. 处理后通过校验
	if err := ValidateSurface(prepared, nil); err != nil {
		t.Fatalf("PrepareComponents 后应通过校验：%v", err)
	}
}

func TestSubmissionSummary(t *testing.T) {
	formComponents := []map[string]protocol.A2UIValue{
		{
			"id":        protocol.A2UIString("root"),
			"component": protocol.A2UIString(ComponentColumn),
			"children":  protocol.A2UIArray(protocol.A2UIString("version"), protocol.A2UIString("push"), protocol.A2UIString("note"), protocol.A2UIString("go")),
		},
		{
			"id":        protocol.A2UIString("version"),
			"component": protocol.A2UIString(ComponentChoicePicker),
			"label":     protocol.A2UIString("发布版本号"),
			"options": protocol.A2UIArray(
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("0.5.0（推荐）"), "value": protocol.A2UIString("0.5.0")}),
				protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("0.4.9"), "value": protocol.A2UIString("0.4.9")}),
			),
			"value": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/version")}),
		},
		{
			"id":        protocol.A2UIString("push"),
			"component": protocol.A2UIString(ComponentCheckBox),
			"label":     protocol.A2UIString("推送 main"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/nested/pushMain")}),
		},
		{
			"id":        protocol.A2UIString("note"),
			"component": protocol.A2UIString(ComponentTextField),
			"label":     protocol.A2UIString("备注"),
			"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/note")}),
		},
		{
			"id":        protocol.A2UIString("go"),
			"component": protocol.A2UIString(ComponentButton),
			"child":     protocol.A2UIString("go_text"),
			"action":    protocol.A2UIObject(map[string]protocol.A2UIValue{"event": protocol.A2UIObject(map[string]protocol.A2UIValue{"name": protocol.A2UIString("confirm")})}),
		},
		{"id": protocol.A2UIString("go_text"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("确认发布")},
	}

	surface := protocol.BotSurface{
		ID:         "s1",
		BotID:      "b1",
		Mode:       protocol.SurfaceModeBlocking,
		Status:     protocol.SurfaceStatusResolved,
		Components: formComponents,
	}

	fields := submissionSummary(surface, "confirm", nil, map[string]protocol.A2UIValue{
		"version": protocol.A2UIArray(protocol.A2UIString("0.5.0"), protocol.A2UIString("0.4.9")),
		"nested":  protocol.A2UIObject(map[string]protocol.A2UIValue{"pushMain": protocol.A2UIBool(true)}),
		"note":    protocol.A2UIString("   "),
	})
	want := []submittedFieldEntry{
		{Label: "发布版本号", Value: "0.5.0（推荐）、0.4.9"},
		{Label: "推送 main", Value: "是"},
	}
	if !reflect.DeepEqual(fields, want) {
		t.Fatalf("表单摘要不匹配:\n got=%#v\nwant=%#v", fields, want)
	}
	if formatted := formatSubmissionSummary(fields); formatted != "发布版本号：0.5.0（推荐）、0.4.9；推送 main：是" {
		t.Fatalf("格式化摘要不匹配：%q", formatted)
	}

	// 纯按钮卡片回退到按钮文案
	btnSurface := protocol.BotSurface{
		ID:     "s2",
		BotID:  "b1",
		Status: protocol.SurfaceStatusResolved,
		Components: []map[string]protocol.A2UIValue{
			{"id": protocol.A2UIString("root"), "component": protocol.A2UIString(ComponentRow), "children": protocol.A2UIArray(protocol.A2UIString("go"))},
			{"id": protocol.A2UIString("go"), "component": protocol.A2UIString(ComponentButton), "child": protocol.A2UIString("go_text"), "action": protocol.A2UIObject(map[string]protocol.A2UIValue{"event": protocol.A2UIObject(map[string]protocol.A2UIValue{"name": protocol.A2UIString("go")})})},
			{"id": protocol.A2UIString("go_text"), "component": protocol.A2UIString(ComponentText), "text": protocol.A2UIString("开始截图")},
		},
	}
	btnFields := submissionSummary(btnSurface, "go", nil, map[string]protocol.A2UIValue{})
	wantBtn := []submittedFieldEntry{{Value: "开始截图"}}
	if !reflect.DeepEqual(btnFields, wantBtn) {
		t.Fatalf("纯按钮摘要不匹配:\n got=%#v\nwant=%#v", btnFields, wantBtn)
	}

	// dismissed 或未提交返回空
	dismissed := surface
	dismissed.Status = protocol.SurfaceStatusDismissed
	if got := submissionSummary(dismissed, "confirm", nil, nil); len(got) != 0 {
		t.Fatalf("已取消卡片应返回空摘要，实际 %#v", got)
	}
	if got := submissionSummary(surface, "", nil, nil); len(got) != 0 {
		t.Fatalf("未提交卡片应返回空摘要，实际 %#v", got)
	}
}
