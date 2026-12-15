package a2ui

import (
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// submittedFieldEntry 卡片提交内容摘要中的单项（Label 为空表示纯动作按钮文案）。
type submittedFieldEntry struct {
	Label string `json:"label,omitempty"`
	Value string `json:"value"`
}

// submissionSummary 根据卡片组件树与提交动作生成人类可读的提交摘要，语义与 Swift BotSurface+Submission 一致：
// 输入控件按出现顺序列出「标题：值」（选择题映射为选项文案、勾选框显示是/否、空文本忽略）；
// 没有输入控件时列出用户点击的按钮文字；已取消或未提交时返回空切片。
func submissionSummary(
	surface protocol.BotSurface,
	actionName string,
	context map[string]protocol.A2UIValue,
	data map[string]protocol.A2UIValue,
) []submittedFieldEntry {
	_ = context
	if surface.Status == protocol.SurfaceStatusDismissed {
		return nil
	}
	resolvedAction := strings.TrimSpace(actionName)
	if resolvedAction == "" && surface.LastAction != nil {
		resolvedAction = strings.TrimSpace(surface.LastAction.Name)
	}
	if resolvedAction == "" {
		return nil
	}

	values := data
	if values == nil && surface.LastAction != nil && surface.LastAction.Data != nil {
		values = surface.LastAction.Data
	}
	if values == nil {
		values = surface.Data
	}
	if values == nil {
		values = map[string]protocol.A2UIValue{}
	}

	byID := make(map[string]map[string]protocol.A2UIValue, len(surface.Components))
	for _, comp := range surface.Components {
		if id, ok := stringProp(comp, "id"); ok && id != "" {
			if _, exists := byID[id]; !exists {
				byID[id] = comp
			}
		}
	}

	fields := make([]submittedFieldEntry, 0)
	for _, comp := range surface.Components {
		if field, ok := submittedField(comp, values); ok {
			fields = append(fields, field)
		}
	}
	if len(fields) > 0 {
		return fields
	}

	// 无表单输入值时，回退显示用户触发动作的按钮文本。
	for _, comp := range surface.Components {
		kind, _ := stringProp(comp, "component")
		if kind != ComponentButton {
			continue
		}
		if ActionName(comp) != resolvedAction {
			continue
		}
		childID, ok := stringProp(comp, "child")
		if !ok || childID == "" {
			return nil
		}
		text, ok := stringProp(byID[childID], "text")
		if !ok || strings.TrimSpace(text) == "" {
			return nil
		}
		return []submittedFieldEntry{{Value: text}}
	}
	return nil
}

// formatSubmissionSummary 将提交摘要字段列表拼成单行人类可读文本（项之间以全角分号分隔）。
func formatSubmissionSummary(fields []submittedFieldEntry) string {
	if len(fields) == 0 {
		return ""
	}
	parts := make([]string, 0, len(fields))
	for _, f := range fields {
		if f.Label != "" {
			parts = append(parts, f.Label+"："+f.Value)
		} else {
			parts = append(parts, f.Value)
		}
	}
	return strings.Join(parts, "；")
}

func submittedField(comp map[string]protocol.A2UIValue, values map[string]protocol.A2UIValue) (submittedFieldEntry, bool) {
	kind, ok := stringProp(comp, "component")
	if !ok {
		return submittedFieldEntry{}, false
	}
	bindingVal, ok := comp["value"]
	if !ok {
		return submittedFieldEntry{}, false
	}
	path, ok := BindingPath(bindingVal)
	if !ok || strings.Trim(path, "/") == "" {
		return submittedFieldEntry{}, false
	}
	val, found := LookupPath(path, values)
	if !found {
		return submittedFieldEntry{}, false
	}

	var text string
	switch {
	case kind == ComponentChoicePicker:
		text = choiceText(val, comp["options"])
	case kind == ComponentCheckBox && val.Kind == protocol.A2UIKindBool:
		if val.Bool {
			text = "是"
		} else {
			text = "否"
		}
	case val.Kind == protocol.A2UIKindString:
		text = val.Str
	case val.Kind == protocol.A2UIKindInt:
		text = strconv.FormatInt(val.Int, 10)
	case val.Kind == protocol.A2UIKindFloat:
		text = strconv.FormatFloat(val.Float, 'f', -1, 64)
	default:
		return submittedFieldEntry{}, false
	}

	if strings.TrimSpace(text) == "" {
		return submittedFieldEntry{}, false
	}
	label, _ := stringProp(comp, "label")
	return submittedFieldEntry{Label: label, Value: text}, true
}

// choiceText 将选择题值（单选字符串或多选数组）映射为选项 label，多选用顿号连接。
func choiceText(val protocol.A2UIValue, options protocol.A2UIValue) string {
	var picked []string
	switch val.Kind {
	case protocol.A2UIKindArray:
		for _, item := range val.Array {
			if item.Kind == protocol.A2UIKindString {
				picked = append(picked, item.Str)
			}
		}
	case protocol.A2UIKindString:
		picked = []string{val.Str}
	default:
		return ""
	}
	labels := make(map[string]string)
	if options.Kind == protocol.A2UIKindArray {
		for _, item := range options.Array {
			if item.Kind != protocol.A2UIKindObject {
				continue
			}
			optVal, ok := stringProp(item.Object, "value")
			if !ok {
				continue
			}
			if optLabel, hasLabel := stringProp(item.Object, "label"); hasLabel {
				labels[optVal] = optLabel
			} else {
				labels[optVal] = optVal
			}
		}
	}
	resolved := make([]string, 0, len(picked))
	for _, p := range picked {
		if label, ok := labels[p]; ok {
			resolved = append(resolved, label)
		} else {
			resolved = append(resolved, p)
		}
	}
	return strings.Join(resolved, "、")
}
