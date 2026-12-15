package a2ui

import (
	"reflect"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestValuesHelpers(t *testing.T) {
	dataModel := map[string]protocol.A2UIValue{
		"user": protocol.A2UIObject(map[string]protocol.A2UIValue{
			"name":    protocol.A2UIString("Lumi"),
			"age":     protocol.A2UIFloat(24.0),
			"ratio":   protocol.A2UIFloat(3.25),
			"enabled": protocol.A2UIString("yes"),
			"tags": protocol.A2UIValue{
				Kind: protocol.A2UIKindArray,
				Array: []protocol.A2UIValue{
					protocol.A2UIString("go"),
					protocol.A2UIInt(2),
				},
			},
		}),
	}

	// BindingPath 支持 @path 与 path
	if p, ok := BindingPath(protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/user/name")})); !ok || p != "/user/name" {
		t.Fatalf("BindingPath(@path) 失败: got (%q, %v)", p, ok)
	}
	if p, ok := BindingPath(protocol.A2UIObject(map[string]protocol.A2UIValue{"path": protocol.A2UIString("/user/name")})); !ok || p != "/user/name" {
		t.Fatalf("BindingPath(path) 失败: got (%q, %v)", p, ok)
	}

	// LookupPath / ResolveString / ResolveBool / ResolveStringArray
	if s, ok := ResolveString(protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/user/name")}), dataModel); !ok || s != "Lumi" {
		t.Fatalf("ResolveString 失败: got (%q, %v)", s, ok)
	}
	if b, ok := ResolveBool(protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/user/enabled")}), dataModel); !ok || !b {
		t.Fatalf("ResolveBool 失败: got (%v, %v)", b, ok)
	}
	tags := ResolveStringArray(protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/user/tags")}), dataModel)
	if !reflect.DeepEqual(tags, []string{"go", "2"}) {
		t.Fatalf("ResolveStringArray 失败: got %v", tags)
	}

	// DisplayText / NumberValue / ToAny
	ageVal, _ := LookupPath("/user/age", dataModel)
	if text, ok := DisplayText(ageVal); !ok || text != "24" {
		t.Fatalf("DisplayText 整数值浮点应省略 .0: got (%q, %v)", text, ok)
	}
	ratioVal, _ := LookupPath("/user/ratio", dataModel)
	if text, ok := DisplayText(ratioVal); !ok || text != "3.25" {
		t.Fatalf("DisplayText 小数展示失败: got (%q, %v)", text, ok)
	}
	if n, ok := NumberValue(protocol.A2UIString(" 42.5 ")); !ok || n != 42.5 {
		t.Fatalf("NumberValue 字符串解析失败: got (%v, %v)", n, ok)
	}
	if _, ok := ToAny(protocol.A2UIValue{Kind: protocol.A2UIKindNull}); ok {
		t.Fatalf("ToAny(Null) 应返回 false")
	}

	// ChildIDs 与 ActionName
	comp := map[string]protocol.A2UIValue{
		"child": protocol.A2UIString("c0"),
		"children": protocol.A2UIObject(map[string]protocol.A2UIValue{
			"explicitList": {
				Kind: protocol.A2UIKindArray,
				Array: []protocol.A2UIValue{
					protocol.A2UIString("c1"),
					protocol.A2UIString("c2"),
				},
			},
		}),
		"action": protocol.A2UIObject(map[string]protocol.A2UIValue{
			"event": protocol.A2UIObject(map[string]protocol.A2UIValue{
				"name": protocol.A2UIString("confirm"),
			}),
		}),
	}
	if ids := ChildIDs(comp); !reflect.DeepEqual(ids, []string{"c0", "c1", "c2"}) {
		t.Fatalf("ChildIDs 失败: got %v", ids)
	}
	if act := ActionName(comp); act != "confirm" {
		t.Fatalf("ActionName 失败: got %q", act)
	}
}
