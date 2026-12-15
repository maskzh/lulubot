package a2ui

import (
	"math"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// A2UI 数值展示与路径解析常量。
const (
	// maxDisplayIntegerFloat 可省略小数尾零直接按整数展示的浮点绝对值上限。
	maxDisplayIntegerFloat = 1e15
)

// BindingPath 提取 A2UI 数据绑定对象（`{"@path": "/a/b"}` 或 `{"path": "/a/b"}`）中的路径字符串。
func BindingPath(v protocol.A2UIValue) (string, bool) {
	if v.Kind != protocol.A2UIKindObject {
		return "", false
	}
	if p, ok := stringProp(v.Object, "@path"); ok && p != "" {
		return p, true
	}
	if p, ok := stringProp(v.Object, "path"); ok && p != "" {
		return p, true
	}
	return "", false
}

// LookupPath 按 "/a/b" 形式的数据路径在 dataModel 中逐层取值；
// 当路径仅含 "/" 或为空时返回根数据模型对象本身。
func LookupPath(path string, root map[string]protocol.A2UIValue) (protocol.A2UIValue, bool) {
	parts := strings.Split(path, "/")
	segments := make([]string, 0, len(parts))
	for _, p := range parts {
		if p != "" {
			segments = append(segments, p)
		}
	}
	if len(segments) == 0 {
		return protocol.A2UIObject(root), true
	}
	current := protocol.A2UIObject(root)
	for _, seg := range segments {
		if current.Kind != protocol.A2UIKindObject {
			return protocol.A2UIValue{}, false
		}
		next, exists := current.Object[seg]
		if !exists {
			return protocol.A2UIValue{}, false
		}
		current = next
	}
	return current, true
}

// ResolveValue 解析 A2UI 属性值：若为数据绑定则从 dataModel 中取值，否则直接返回字面量；Null 返回 false。
func ResolveValue(val protocol.A2UIValue, dataModel map[string]protocol.A2UIValue) (protocol.A2UIValue, bool) {
	if val.Kind == protocol.A2UIKindNull {
		return protocol.A2UIValue{}, false
	}
	if path, ok := BindingPath(val); ok {
		return LookupPath(path, dataModel)
	}
	return val, true
}

// ResolveString 解析 A2UI 属性值为标量字符串。
func ResolveString(val protocol.A2UIValue, dataModel map[string]protocol.A2UIValue) (string, bool) {
	resolved, ok := ResolveValue(val, dataModel)
	if !ok {
		return "", false
	}
	return ScalarString(resolved)
}

// ResolveBool 解析 A2UI 属性值为布尔值（兼容 true/yes/1 字符串）。
func ResolveBool(val protocol.A2UIValue, dataModel map[string]protocol.A2UIValue) (bool, bool) {
	resolved, ok := ResolveValue(val, dataModel)
	if !ok {
		return false, false
	}
	switch resolved.Kind {
	case protocol.A2UIKindBool:
		return resolved.Bool, true
	case protocol.A2UIKindString:
		s := strings.TrimSpace(strings.ToLower(resolved.Str))
		if s == "true" || s == "yes" || s == "1" {
			return true, true
		}
		return false, true
	default:
		return false, false
	}
}

// ResolveStringArray 解析 A2UI 属性值为字符串切片（单个非空字符串自动封装为单元素切片）。
func ResolveStringArray(val protocol.A2UIValue, dataModel map[string]protocol.A2UIValue) []string {
	resolved, ok := ResolveValue(val, dataModel)
	if !ok {
		return nil
	}
	switch resolved.Kind {
	case protocol.A2UIKindArray:
		out := make([]string, 0, len(resolved.Array))
		for _, item := range resolved.Array {
			if s, ok := ScalarString(item); ok {
				out = append(out, s)
			}
		}
		return out
	case protocol.A2UIKindString:
		if resolved.Str != "" {
			return []string{resolved.Str}
		}
	}
	return nil
}

// ChildIDs 按出现顺序提取组件引用的全部直接子组件 ID（支持 child、children 数组与 children.explicitList）。
func ChildIDs(comp map[string]protocol.A2UIValue) []string {
	var ids []string
	if single, ok := comp["child"]; ok && single.Kind == protocol.A2UIKindString && single.Str != "" {
		ids = append(ids, single.Str)
	}
	if children, ok := comp["children"]; ok {
		switch children.Kind {
		case protocol.A2UIKindArray:
			for _, item := range children.Array {
				if item.Kind == protocol.A2UIKindString && item.Str != "" {
					ids = append(ids, item.Str)
				}
			}
		case protocol.A2UIKindObject:
			if list, ok := children.Object["explicitList"]; ok && list.Kind == protocol.A2UIKindArray {
				for _, item := range list.Array {
					if item.Kind == protocol.A2UIKindString && item.Str != "" {
						ids = append(ids, item.Str)
					}
				}
			}
		}
	}
	return ids
}

// ActionName 提取按钮等组件的动作事件名称（优先 action.event.name，兼容 action.name）。
func ActionName(comp map[string]protocol.A2UIValue) string {
	actionVal, ok := comp["action"]
	if !ok || actionVal.Kind != protocol.A2UIKindObject {
		return ""
	}
	if eventVal, ok := actionVal.Object["event"]; ok && eventVal.Kind == protocol.A2UIKindObject {
		if nameVal, ok := eventVal.Object["name"]; ok && nameVal.Kind == protocol.A2UIKindString && nameVal.Str != "" {
			return nameVal.Str
		}
	}
	if nameVal, ok := actionVal.Object["name"]; ok && nameVal.Kind == protocol.A2UIKindString && nameVal.Str != "" {
		return nameVal.Str
	}
	return ""
}

// ScalarString 将标量 A2UIValue（字符串/整数/浮点/布尔）转为字符串。
func ScalarString(v protocol.A2UIValue) (string, bool) {
	switch v.Kind {
	case protocol.A2UIKindString:
		return v.Str, true
	case protocol.A2UIKindInt:
		return strconv.FormatInt(v.Int, 10), true
	case protocol.A2UIKindFloat:
		return strconv.FormatFloat(v.Float, 'f', -1, 64), true
	case protocol.A2UIKindBool:
		if v.Bool {
			return "true", true
		}
		return "false", true
	default:
		return "", false
	}
}

// DisplayText 将标量 A2UIValue 格式化为面向展示的文本（整数值浮点自动省略 .0）。
func DisplayText(v protocol.A2UIValue) (string, bool) {
	if v.Kind == protocol.A2UIKindFloat && math.Round(v.Float) == v.Float && math.Abs(v.Float) < maxDisplayIntegerFloat {
		return strconv.FormatInt(int64(v.Float), 10), true
	}
	return ScalarString(v)
}

// NumberValue 将整数、浮点或数字字符串形式的 A2UIValue 解析为 float64。
func NumberValue(v protocol.A2UIValue) (float64, bool) {
	switch v.Kind {
	case protocol.A2UIKindInt:
		return float64(v.Int), true
	case protocol.A2UIKindFloat:
		return v.Float, true
	case protocol.A2UIKindString:
		f, err := strconv.ParseFloat(strings.TrimSpace(v.Str), 64)
		if err != nil {
			return 0, false
		}
		return f, true
	default:
		return 0, false
	}
}

// ToAny 将 A2UIValue 递归转为 Go 原生值（bool / int64 / float64 / string / []any / map[string]any）；Null 返回 false。
func ToAny(v protocol.A2UIValue) (any, bool) {
	switch v.Kind {
	case protocol.A2UIKindNull:
		return nil, false
	case protocol.A2UIKindBool:
		return v.Bool, true
	case protocol.A2UIKindInt:
		return v.Int, true
	case protocol.A2UIKindFloat:
		return v.Float, true
	case protocol.A2UIKindString:
		return v.Str, true
	case protocol.A2UIKindArray:
		out := make([]any, 0, len(v.Array))
		for _, item := range v.Array {
			if converted, ok := ToAny(item); ok {
				out = append(out, converted)
			}
		}
		return out, true
	case protocol.A2UIKindObject:
		out := make(map[string]any, len(v.Object))
		for k, val := range v.Object {
			if converted, ok := ToAny(val); ok {
				out[k] = converted
			}
		}
		return out, true
	default:
		return nil, false
	}
}
