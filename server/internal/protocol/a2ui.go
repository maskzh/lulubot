package protocol

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strconv"
)

// A2UIKind 表示 A2UIValue 的底层 JSON 值种类。
type A2UIKind int

// A2UIValue 支持的 JSON 值种类常量。
const (
	// A2UIKindNull JSON null 值。
	A2UIKindNull A2UIKind = iota
	// A2UIKindBool JSON 布尔值。
	A2UIKindBool
	// A2UIKindInt JSON 整数值。
	A2UIKindInt
	// A2UIKindFloat JSON 浮点数值。
	A2UIKindFloat
	// A2UIKindString JSON 字符串值。
	A2UIKindString
	// A2UIKindArray JSON 数组值。
	A2UIKindArray
	// A2UIKindObject JSON 对象值。
	A2UIKindObject
)

// A2UIValue 通用无损 A2UI JSON 值，用于在 BotSurface 与线协议之间传递动态组件树与数据模型。
type A2UIValue struct {
	Kind   A2UIKind             `json:"-"`
	Bool   bool                 `json:"-"`
	Int    int64                `json:"-"`
	Float  float64              `json:"-"`
	Str    string               `json:"-"`
	Array  []A2UIValue          `json:"-"`
	Object map[string]A2UIValue `json:"-"`
}

// A2UINull 构造 null 类型的 A2UIValue。
func A2UINull() A2UIValue { return A2UIValue{Kind: A2UIKindNull} }

// A2UIBool 构造布尔类型的 A2UIValue。
func A2UIBool(v bool) A2UIValue { return A2UIValue{Kind: A2UIKindBool, Bool: v} }

// A2UIInt 构造整数类型的 A2UIValue。
func A2UIInt(v int64) A2UIValue { return A2UIValue{Kind: A2UIKindInt, Int: v} }

// A2UIFloat 构造浮点数类型的 A2UIValue。
func A2UIFloat(v float64) A2UIValue { return A2UIValue{Kind: A2UIKindFloat, Float: v} }

// A2UIString 构造字符串类型的 A2UIValue。
func A2UIString(v string) A2UIValue { return A2UIValue{Kind: A2UIKindString, Str: v} }

// A2UIArray 构造数组类型的 A2UIValue。
func A2UIArray(v ...A2UIValue) A2UIValue {
	if v == nil {
		v = []A2UIValue{}
	}
	return A2UIValue{Kind: A2UIKindArray, Array: v}
}

// A2UIObject 构造对象类型的 A2UIValue。
func A2UIObject(v map[string]A2UIValue) A2UIValue {
	if v == nil {
		v = map[string]A2UIValue{}
	}
	return A2UIValue{Kind: A2UIKindObject, Object: v}
}

// MarshalJSON 按底层 JSON 种类无损编码。
func (v A2UIValue) MarshalJSON() ([]byte, error) {
	switch v.Kind {
	case A2UIKindNull:
		return []byte("null"), nil
	case A2UIKindBool:
		return json.Marshal(v.Bool)
	case A2UIKindInt:
		return json.Marshal(v.Int)
	case A2UIKindFloat:
		return json.Marshal(v.Float)
	case A2UIKindString:
		return json.Marshal(v.Str)
	case A2UIKindArray:
		if v.Array == nil {
			return []byte("[]"), nil
		}
		return json.Marshal(v.Array)
	case A2UIKindObject:
		if v.Object == nil {
			return []byte("{}"), nil
		}
		return json.Marshal(v.Object)
	default:
		return []byte("null"), nil
	}
}

// UnmarshalJSON 解码任意合法 JSON 值并保留整数与浮点数区分。
func (v *A2UIValue) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		*v = A2UINull()
		return nil
	}
	switch trimmed[0] {
	case 't', 'f':
		var b bool
		if err := json.Unmarshal(trimmed, &b); err != nil {
			return err
		}
		*v = A2UIBool(b)
		return nil
	case '"':
		var s string
		if err := json.Unmarshal(trimmed, &s); err != nil {
			return err
		}
		*v = A2UIString(s)
		return nil
	case '[':
		var arr []A2UIValue
		if err := json.Unmarshal(trimmed, &arr); err != nil {
			return err
		}
		if arr == nil {
			arr = []A2UIValue{}
		}
		*v = A2UIValue{Kind: A2UIKindArray, Array: arr}
		return nil
	case '{':
		var obj map[string]A2UIValue
		if err := json.Unmarshal(trimmed, &obj); err != nil {
			return err
		}
		if obj == nil {
			obj = map[string]A2UIValue{}
		}
		*v = A2UIValue{Kind: A2UIKindObject, Object: obj}
		return nil
	default:
		raw := string(trimmed)
		if !bytes.ContainsAny(trimmed, ".eE") {
			if i, err := strconv.ParseInt(raw, 10, 64); err == nil {
				*v = A2UIInt(i)
				return nil
			}
		}
		f, err := strconv.ParseFloat(raw, 64)
		if err != nil {
			return fmt.Errorf("不支持的 A2UI JSON 数值 %q: %w", raw, err)
		}
		*v = A2UIFloat(f)
		return nil
	}
}
