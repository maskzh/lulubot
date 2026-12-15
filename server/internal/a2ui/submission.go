package a2ui

import (
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// SubmittedField 卡片提交内容摘要中的单项（Label 为空表示纯动作按钮文案）。
type SubmittedField struct {
	Label string `json:"label,omitempty"`
	Value string `json:"value"`
}

// SubmissionSummary 根据卡片组件树与提交动作生成人类可读的提交摘要，语义与 Swift BotSurface+Submission 一致：
// 输入控件按出现顺序列出「标题：值」（选择题映射为选项文案、勾选框显示是/否、空文本忽略）；
// 没有输入控件时列出用户点击的按钮文字；已取消或未提交时返回空切片。
func SubmissionSummary(
	surface protocol.BotSurface,
	actionName string,
	context map[string]protocol.A2UIValue,
	data map[string]protocol.A2UIValue,
) []SubmittedField {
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

	fields := make([]SubmittedField, 0)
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
		if buttonEventName(comp) != resolvedAction {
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
		return []SubmittedField{{Value: text}}
	}
	return nil
}

// FormatSubmissionSummary 将提交摘要字段列表拼成单行人类可读文本（项之间以全角分号分隔）。
func FormatSubmissionSummary(fields []SubmittedField) string {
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

func submittedField(comp map[string]protocol.A2UIValue, values map[string]protocol.A2UIValue) (SubmittedField, bool) {
	kind, ok := stringProp(comp, "component")
	if !ok {
		return SubmittedField{}, false
	}
	bindingVal, ok := comp["value"]
	if !ok || bindingVal.Kind != protocol.A2UIKindObject {
		return SubmittedField{}, false
	}
	path, ok := bindingPath(bindingVal.Object)
	if !ok {
		return SubmittedField{}, false
	}
	val, found := lookupPath(path, values)
	if !found {
		return SubmittedField{}, false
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
		return SubmittedField{}, false
	}

	if strings.TrimSpace(text) == "" {
		return SubmittedField{}, false
	}
	label, _ := stringProp(comp, "label")
	return SubmittedField{Label: label, Value: text}, true
}

func bindingPath(obj map[string]protocol.A2UIValue) (string, bool) {
	if p, ok := stringProp(obj, "@path"); ok && p != "" {
		return p, true
	}
	if p, ok := stringProp(obj, "path"); ok && p != "" {
		return p, true
	}
	return "", false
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

// lookupPath 按 "/a/b" 形式的数据路径在 dataModel 中逐层取值。
func lookupPath(path string, values map[string]protocol.A2UIValue) (protocol.A2UIValue, bool) {
	rawSegments := strings.Split(path, "/")
	keys := make([]string, 0, len(rawSegments))
	for _, seg := range rawSegments {
		if seg != "" {
			keys = append(keys, seg)
		}
	}
	if len(keys) == 0 {
		return protocol.A2UIValue{}, false
	}
	current, ok := values[keys[0]]
	if !ok {
		return protocol.A2UIValue{}, false
	}
	for _, key := range keys[1:] {
		if current.Kind != protocol.A2UIKindObject {
			return protocol.A2UIValue{}, false
		}
		next, exists := current.Object[key]
		if !exists {
			return protocol.A2UIValue{}, false
		}
		current = next
	}
	return current, true
}

func buttonEventName(button map[string]protocol.A2UIValue) string {
	actionVal, ok := button["action"]
	if !ok || actionVal.Kind != protocol.A2UIKindObject {
		return ""
	}
	eventVal, ok := actionVal.Object["event"]
	if !ok || eventVal.Kind != protocol.A2UIKindObject {
		return ""
	}
	name, _ := stringProp(eventVal.Object, "name")
	return name
}
