package a2ui

import (
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// A2UI v1.0 协议与组件目录常量。
const (
	// ProtocolVersion A2UI 协议版本号（使用 v1.0 内联 components + dataModel 信封）。
	ProtocolVersion = "1.0"
	// BasicCatalogURI A2UI v1.0 基础组件目录标识（与官方 V10BasicCatalog.catalogURI 一致）。
	BasicCatalogURI = "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"
	// ExtensionCatalogID Lulu Bot 扩展组件库标识（用于标注 Table 与 Chart 组件）。
	ExtensionCatalogID = "https://lulubot.app/a2ui/catalogs/lulu/v1/catalog.json"
	// RootComponentID A2UI 卡片组件树约定的根组件 ID。
	RootComponentID = "root"
)

// A2UI 基础组件与 Lulu Bot 扩展组件名称常量。
const (
	// ComponentColumn 纵向布局容器组件。
	ComponentColumn = "Column"
	// ComponentRow 横向布局容器组件。
	ComponentRow = "Row"
	// ComponentCard 卡片外框容器组件。
	ComponentCard = "Card"
	// ComponentText 文本展示组件。
	ComponentText = "Text"
	// ComponentButton 交互按钮组件。
	ComponentButton = "Button"
	// ComponentChoicePicker 单选/多选选择器组件。
	ComponentChoicePicker = "ChoicePicker"
	// ComponentTextField 文本输入组件。
	ComponentTextField = "TextField"
	// ComponentCheckBox 复选框组件。
	ComponentCheckBox = "CheckBox"
	// ComponentSlider 滑块数值输入组件。
	ComponentSlider = "Slider"
	// ComponentDateTimeInput 日期时间输入组件。
	ComponentDateTimeInput = "DateTimeInput"
	// ComponentDivider 分割线组件。
	ComponentDivider = "Divider"
	// ComponentTabs 标签页切换容器组件。
	ComponentTabs = "Tabs"
	// ComponentList 列表容器组件。
	ComponentList = "List"
	// ComponentIcon 图标组件。
	ComponentIcon = "Icon"
	// ComponentImage 图片组件。
	ComponentImage = "Image"
	// ComponentTable Lulu Bot 扩展表格组件。
	ComponentTable = "Table"
	// ComponentChart Lulu Bot 扩展图表组件。
	ComponentChart = "Chart"
)

// 图的循环检测三色标记常量。
const (
	// visitUnvisited 尚未访问的组件节点。
	visitUnvisited uint8 = 0
	// visitVisiting 当前 DFS 路径中正在访问的组件节点。
	visitVisiting uint8 = 1
	// visitVisited 已完成环检测的组件节点。
	visitVisited uint8 = 2
)

// ValidationError A2UI 组件树校验失败时返回的结构化错误。
type ValidationError struct {
	Message string
}

// Error 返回可读的中文校验错误信息。
func (e *ValidationError) Error() string {
	return e.Message
}

func validationErr(format string, args ...any) error {
	return &ValidationError{Message: fmt.Sprintf(format, args...)}
}

// NormalizeBindings 将组件树中 `{"path": "/x"}` 写法的数据绑定统一规范化为 `{"@path": "/x"}`，
// 并保持已有 `{"@path": "/x"}` 原样不变（深拷贝，不修改入参）。
func NormalizeBindings(components []map[string]protocol.A2UIValue) []map[string]protocol.A2UIValue {
	if components == nil {
		return nil
	}
	out := make([]map[string]protocol.A2UIValue, len(components))
	for i, comp := range components {
		if comp == nil {
			out[i] = nil
			continue
		}
		cloned := make(map[string]protocol.A2UIValue, len(comp))
		for k, v := range comp {
			cloned[k] = normalizeValue(v)
		}
		out[i] = cloned
	}
	return out
}

func normalizeValue(v protocol.A2UIValue) protocol.A2UIValue {
	switch v.Kind {
	case protocol.A2UIKindObject:
		if len(v.Object) == 1 {
			if p, ok := v.Object["path"]; ok && p.Kind == protocol.A2UIKindString {
				return protocol.A2UIObject(map[string]protocol.A2UIValue{
					"@path": protocol.A2UIString(p.Str),
				})
			}
		}
		cloned := make(map[string]protocol.A2UIValue, len(v.Object))
		for k, item := range v.Object {
			cloned[k] = normalizeValue(item)
		}
		return protocol.A2UIObject(cloned)
	case protocol.A2UIKindArray:
		cloned := make([]protocol.A2UIValue, len(v.Array))
		for i, item := range v.Array {
			cloned[i] = normalizeValue(item)
		}
		return protocol.A2UIValue{Kind: protocol.A2UIKindArray, Array: cloned}
	default:
		return v
	}
}

// DropDuplicateChildren 去掉父容器 children 中对「已是某组件单个 child」的重复引用
// （例如 Button 的标签 Text 又被同时列进父 Column 的 children 时只保留在 Button 内）。
func DropDuplicateChildren(components []map[string]protocol.A2UIValue) []map[string]protocol.A2UIValue {
	if components == nil {
		return nil
	}
	owned := make(map[string]struct{})
	for _, comp := range components {
		if id, ok := stringProp(comp, "child"); ok && id != "" {
			owned[id] = struct{}{}
		}
	}
	if len(owned) == 0 {
		return cloneComponents(components)
	}
	filterList := func(items []protocol.A2UIValue) []protocol.A2UIValue {
		filtered := make([]protocol.A2UIValue, 0, len(items))
		for _, item := range items {
			if item.Kind == protocol.A2UIKindString {
				if _, isOwned := owned[item.Str]; isOwned {
					continue
				}
			}
			filtered = append(filtered, item)
		}
		return filtered
	}
	out := make([]map[string]protocol.A2UIValue, len(components))
	for i, comp := range components {
		cleaned := cloneComponentMap(comp)
		childrenVal, hasChildren := cleaned["children"]
		if !hasChildren {
			out[i] = cleaned
			continue
		}
		switch childrenVal.Kind {
		case protocol.A2UIKindArray:
			cleaned["children"] = protocol.A2UIValue{Kind: protocol.A2UIKindArray, Array: filterList(childrenVal.Array)}
		case protocol.A2UIKindObject:
			if listVal, ok := childrenVal.Object["explicitList"]; ok && listVal.Kind == protocol.A2UIKindArray {
				obj := make(map[string]protocol.A2UIValue, len(childrenVal.Object))
				for k, v := range childrenVal.Object {
					obj[k] = v
				}
				obj["explicitList"] = protocol.A2UIValue{Kind: protocol.A2UIKindArray, Array: filterList(listVal.Array)}
				cleaned["children"] = protocol.A2UIObject(obj)
			}
		}
		out[i] = cleaned
	}
	return out
}

// TagExtensionComponents 给漏标 "@catalogId" 的扩展组件（Table / Chart）补上扩展组件库标识。
func TagExtensionComponents(components []map[string]protocol.A2UIValue) []map[string]protocol.A2UIValue {
	if components == nil {
		return nil
	}
	out := make([]map[string]protocol.A2UIValue, len(components))
	for i, comp := range components {
		cloned := cloneComponentMap(comp)
		if _, hasCatalog := cloned["@catalogId"]; !hasCatalog {
			if name, ok := stringProp(cloned, "component"); ok && (name == ComponentTable || name == ComponentChart) {
				cloned["@catalogId"] = protocol.A2UIString(ExtensionCatalogID)
			}
		}
		out[i] = cloned
	}
	return out
}

// PrepareComponents 按 render 入口规范依次执行绑定规范化、扩展组件标注与重复子引用清理。
func PrepareComponents(components []map[string]protocol.A2UIValue) []map[string]protocol.A2UIValue {
	return DropDuplicateChildren(TagExtensionComponents(NormalizeBindings(components)))
}

// ValidateSurface 校验 A2UI v1.0 组件树与可选数据模型：
// 检查非空、包含 id="root" 根组件、组件 ID 唯一、所有子引用存在且无环，
// 以及基础组件与 Lulu Bot 扩展组件（Chart / Table）的结构合法性。
func ValidateSurface(components []map[string]protocol.A2UIValue, data map[string]protocol.A2UIValue) error {
	_ = data
	if len(components) == 0 {
		return validationErr("components 不能为空，至少需要包含 id=\"root\" 的根组件。")
	}

	byID := make(map[string]map[string]protocol.A2UIValue, len(components))
	order := make([]string, 0, len(components))

	for i, comp := range components {
		if comp == nil {
			return validationErr("components[%d] 不能为空对象。", i)
		}
		id, ok := stringProp(comp, "id")
		if !ok || strings.TrimSpace(id) == "" {
			return validationErr("components[%d] 缺少有效的字符串字段 id。", i)
		}
		if _, exists := byID[id]; exists {
			return validationErr("组件 id 重复：%q。", id)
		}
		kind, ok := stringProp(comp, "component")
		if !ok || strings.TrimSpace(kind) == "" {
			return validationErr("组件 %q 缺少有效的字符串字段 component。", id)
		}
		byID[id] = comp
		order = append(order, id)
	}

	if _, hasRoot := byID[RootComponentID]; !hasRoot {
		return validationErr("未能解析出 id=\"root\" 的根组件，请确认 components 中存在 id 为 \"root\" 的有效组件。")
	}

	// 逐个校验组件类型、结构字段并收集邻接子引用。
	edges := make(map[string][]string, len(components))
	for _, id := range order {
		comp := byID[id]
		refs, err := validateComponent(id, comp)
		if err != nil {
			return err
		}
		edges[id] = refs
	}

	// 校验所有子引用目标组件均存在。
	for _, id := range order {
		for _, childID := range edges[id] {
			if _, ok := byID[childID]; !ok {
				return validationErr("组件 %q 引用了不存在的子组件 %q。", id, childID)
			}
		}
	}

	// 校验组件引用图无循环。
	state := make(map[string]uint8, len(order))
	var dfs func(id string) error
	dfs = func(id string) error {
		state[id] = visitVisiting
		for _, next := range edges[id] {
			switch state[next] {
			case visitVisiting:
				return validationErr("组件引用存在循环：%q -> %q。", id, next)
			case visitUnvisited:
				if err := dfs(next); err != nil {
					return err
				}
			}
		}
		state[id] = visitVisited
		return nil
	}
	if err := dfs(RootComponentID); err != nil {
		return err
	}
	for _, id := range order {
		if state[id] == visitUnvisited {
			if err := dfs(id); err != nil {
				return err
			}
		}
	}

	return nil
}

func validateComponent(id string, comp map[string]protocol.A2UIValue) ([]string, error) {
	kind, _ := stringProp(comp, "component")
	if catalogVal, hasCatalog := comp["@catalogId"]; hasCatalog {
		if catalogVal.Kind != protocol.A2UIKindString ||
			(catalogVal.Str != BasicCatalogURI && catalogVal.Str != ExtensionCatalogID) {
			return nil, validationErr("组件 %q 的 @catalogId 不受支持。", id)
		}
	}

	switch kind {
	case ComponentColumn, ComponentRow, ComponentList:
		return validateChildrenContainer(id, kind, comp)
	case ComponentCard:
		return validateCard(id, comp)
	case ComponentText:
		if !isDynamicString(comp["text"]) {
			return nil, validationErr("组件 %q（Text）缺少有效的 text 字段。", id)
		}
		return nil, nil
	case ComponentButton:
		return validateButton(id, comp)
	case ComponentChoicePicker:
		return nil, validateChoicePicker(id, comp)
	case ComponentTextField:
		return nil, validateTextField(id, comp)
	case ComponentCheckBox:
		return nil, validateCheckBox(id, comp)
	case ComponentSlider:
		return nil, validateSlider(id, comp)
	case ComponentDateTimeInput:
		return nil, validateDateTimeInput(id, comp)
	case ComponentDivider:
		return nil, validateDivider(id, comp)
	case ComponentTabs:
		return validateTabs(id, comp)
	case ComponentIcon:
		if !isDynamicString(comp["name"]) {
			return nil, validationErr("组件 %q（Icon）缺少有效的 name 字段。", id)
		}
		return nil, nil
	case ComponentImage:
		if !isDynamicString(comp["url"]) {
			return nil, validationErr("组件 %q（Image）缺少有效的 url 字段。", id)
		}
		return nil, nil
	case ComponentTable:
		return nil, validateTable(id, comp)
	case ComponentChart:
		return nil, validateChart(id, comp)
	default:
		return nil, validationErr("组件 %q 使用了不支持的组件类型 %q。", id, kind)
	}
}

func validateChildrenContainer(id, kind string, comp map[string]protocol.A2UIValue) ([]string, error) {
	raw, exists := comp["children"]
	if !exists {
		return nil, validationErr("组件 %q（%s）缺少 children 字段。", id, kind)
	}
	switch raw.Kind {
	case protocol.A2UIKindArray:
		return extractIDList(id, "children", raw.Array)
	case protocol.A2UIKindObject:
		if listVal, ok := raw.Object["explicitList"]; ok {
			if listVal.Kind != protocol.A2UIKindArray {
				return nil, validationErr("组件 %q（%s）的 children.explicitList 必须为字符串数组。", id, kind)
			}
			return extractIDList(id, "children.explicitList", listVal.Array)
		}
		if tmplVal, ok := raw.Object["template"]; ok {
			if tmplVal.Kind != protocol.A2UIKindObject {
				return nil, validationErr("组件 %q（%s）的 children.template 必须为对象。", id, kind)
			}
			compID, ok := stringProp(tmplVal.Object, "componentId")
			if !ok || strings.TrimSpace(compID) == "" {
				return nil, validationErr("组件 %q（%s）的 children.template 缺少有效的 componentId。", id, kind)
			}
			return []string{compID}, nil
		}
		if compID, ok := stringProp(raw.Object, "componentId"); ok && strings.TrimSpace(compID) != "" {
			return []string{compID}, nil
		}
		return nil, validationErr("组件 %q（%s）的 children 对象缺少 explicitList 或 template。", id, kind)
	default:
		return nil, validationErr("组件 %q（%s）的 children 必须为组件 ID 数组或模板对象。", id, kind)
	}
}

func validateCard(id string, comp map[string]protocol.A2UIValue) ([]string, error) {
	childID, ok := stringProp(comp, "child")
	if !ok || strings.TrimSpace(childID) == "" {
		return nil, validationErr("组件 %q（Card）缺少有效的 child 组件 ID。", id)
	}
	return []string{childID}, nil
}

func validateButton(id string, comp map[string]protocol.A2UIValue) ([]string, error) {
	childID, ok := stringProp(comp, "child")
	if !ok || strings.TrimSpace(childID) == "" {
		return nil, validationErr("组件 %q（Button）缺少有效的 child 组件 ID。", id)
	}
	actionVal, exists := comp["action"]
	if !exists || actionVal.Kind != protocol.A2UIKindObject {
		return nil, validationErr("组件 %q（Button）缺少有效的 action 对象。", id)
	}
	if eventVal, hasEvent := actionVal.Object["event"]; hasEvent {
		if eventVal.Kind != protocol.A2UIKindObject {
			return nil, validationErr("组件 %q（Button）的 action.event 必须为对象。", id)
		}
		name, ok := stringProp(eventVal.Object, "name")
		if !ok || strings.TrimSpace(name) == "" {
			return nil, validationErr("组件 %q（Button）的 action.event.name 不能为空。", id)
		}
	} else if fnVal, hasFn := actionVal.Object["functionCall"]; hasFn {
		if fnVal.Kind != protocol.A2UIKindObject {
			return nil, validationErr("组件 %q（Button）的 action.functionCall 必须为对象。", id)
		}
	} else {
		return nil, validationErr("组件 %q（Button）的 action 必须包含 event 或 functionCall。", id)
	}
	return []string{childID}, nil
}

func validateChoicePicker(id string, comp map[string]protocol.A2UIValue) error {
	if variantVal, exists := comp["variant"]; exists {
		if variantVal.Kind != protocol.A2UIKindString ||
			(variantVal.Str != "mutuallyExclusive" && variantVal.Str != "multipleSelection") {
			return validationErr("组件 %q（ChoicePicker）的 variant 仅支持 mutuallyExclusive 或 multipleSelection。", id)
		}
	}
	optsVal, exists := comp["options"]
	if !exists || optsVal.Kind != protocol.A2UIKindArray || len(optsVal.Array) == 0 {
		return validationErr("组件 %q（ChoicePicker）缺少非空 options 数组。", id)
	}
	for idx, item := range optsVal.Array {
		if item.Kind != protocol.A2UIKindObject {
			return validationErr("组件 %q（ChoicePicker）的 options[%d] 必须为对象。", id, idx)
		}
		if !isDynamicString(item.Object["label"]) {
			return validationErr("组件 %q（ChoicePicker）的 options[%d] 缺少有效 label。", id, idx)
		}
		val, ok := stringProp(item.Object, "value")
		if !ok || val == "" {
			return validationErr("组件 %q（ChoicePicker）的 options[%d] 缺少有效字符串 value。", id, idx)
		}
	}
	val, hasValue := comp["value"]
	if !hasValue {
		return validationErr("组件 %q（ChoicePicker）缺少 value 字段。", id)
	}
	if !isChoiceValue(val) {
		return validationErr("组件 %q（ChoicePicker）的 value 必须为字符串、字符串数组或数据绑定。", id)
	}
	return nil
}

func validateTextField(id string, comp map[string]protocol.A2UIValue) error {
	if !isDynamicString(comp["label"]) {
		return validationErr("组件 %q（TextField）缺少有效的 label 字段。", id)
	}
	if v, ok := comp["value"]; ok && !isDynamicString(v) {
		return validationErr("组件 %q（TextField）的 value 必须为字符串或数据绑定。", id)
	}
	if v, ok := comp["text"]; ok && !isDynamicString(v) {
		return validationErr("组件 %q（TextField）的 text 必须为字符串或数据绑定。", id)
	}
	return nil
}

func validateCheckBox(id string, comp map[string]protocol.A2UIValue) error {
	if !isDynamicString(comp["label"]) {
		return validationErr("组件 %q（CheckBox）缺少有效的 label 字段。", id)
	}
	val, exists := comp["value"]
	if !exists || !isDynamicBool(val) {
		return validationErr("组件 %q（CheckBox）缺少有效的布尔值或数据绑定 value。", id)
	}
	return nil
}

func validateSlider(id string, comp map[string]protocol.A2UIValue) error {
	val, exists := comp["value"]
	if !exists || !isDynamicNumber(val) {
		return validationErr("组件 %q（Slider）缺少有效的数值或数据绑定 value。", id)
	}
	var hasMin, hasMax bool
	var minV, maxV float64
	if v, ok := comp["min"]; ok {
		n, okNum := asFloat(v)
		if !okNum {
			return validationErr("组件 %q（Slider）的 min 必须为数字。", id)
		}
		hasMin = true
		minV = n
	}
	if v, ok := comp["max"]; ok {
		n, okNum := asFloat(v)
		if !okNum {
			return validationErr("组件 %q（Slider）的 max 必须为数字。", id)
		}
		hasMax = true
		maxV = n
	}
	if hasMin && hasMax && minV > maxV {
		return validationErr("组件 %q（Slider）的 min 不能大于 max。", id)
	}
	return nil
}

func validateDateTimeInput(id string, comp map[string]protocol.A2UIValue) error {
	val, exists := comp["value"]
	if !exists || !isDynamicString(val) {
		return validationErr("组件 %q（DateTimeInput）缺少有效的字符串或数据绑定 value。", id)
	}
	if v, ok := comp["enableDate"]; ok && v.Kind != protocol.A2UIKindBool {
		return validationErr("组件 %q（DateTimeInput）的 enableDate 必须为布尔值。", id)
	}
	if v, ok := comp["enableTime"]; ok && v.Kind != protocol.A2UIKindBool {
		return validationErr("组件 %q（DateTimeInput）的 enableTime 必须为布尔值。", id)
	}
	return nil
}

func validateDivider(id string, comp map[string]protocol.A2UIValue) error {
	if axisVal, exists := comp["axis"]; exists {
		if axisVal.Kind != protocol.A2UIKindString || (axisVal.Str != "horizontal" && axisVal.Str != "vertical") {
			return validationErr("组件 %q（Divider）的 axis 仅支持 horizontal 或 vertical。", id)
		}
	}
	return nil
}

func validateTabs(id string, comp map[string]protocol.A2UIValue) ([]string, error) {
	itemsVal, exists := comp["tabs"]
	fieldName := "tabs"
	if !exists {
		itemsVal, exists = comp["tabItems"]
		fieldName = "tabItems"
	}
	if !exists || itemsVal.Kind != protocol.A2UIKindArray || len(itemsVal.Array) == 0 {
		return nil, validationErr("组件 %q（Tabs）缺少非空 tabs 数组。", id)
	}
	refs := make([]string, 0, len(itemsVal.Array))
	for idx, item := range itemsVal.Array {
		if item.Kind != protocol.A2UIKindObject {
			return nil, validationErr("组件 %q（Tabs）的 %s[%d] 必须为对象。", id, fieldName, idx)
		}
		if !isDynamicString(item.Object["title"]) {
			return nil, validationErr("组件 %q（Tabs）的 %s[%d] 缺少有效 title。", id, fieldName, idx)
		}
		childID, ok := stringProp(item.Object, "child")
		if !ok || strings.TrimSpace(childID) == "" {
			return nil, validationErr("组件 %q（Tabs）的 %s[%d] 缺少有效 child 组件 ID。", id, fieldName, idx)
		}
		refs = append(refs, childID)
	}
	return refs, nil
}

func validateTable(id string, comp map[string]protocol.A2UIValue) error {
	colsVal, exists := comp["columns"]
	if !exists || colsVal.Kind != protocol.A2UIKindArray || len(colsVal.Array) == 0 {
		return validationErr("组件 %q（Table）缺少非空 columns 数组。", id)
	}
	for idx, item := range colsVal.Array {
		if item.Kind != protocol.A2UIKindObject {
			return validationErr("组件 %q（Table）的 columns[%d] 必须为对象。", id, idx)
		}
		key, ok := stringProp(item.Object, "key")
		if !ok || key == "" {
			return validationErr("组件 %q（Table）的 columns[%d] 缺少字符串 key。", id, idx)
		}
		if _, ok := stringProp(item.Object, "label"); !ok {
			return validationErr("组件 %q（Table）的 columns[%d] 缺少字符串 label。", id, idx)
		}
		if alignVal, hasAlign := item.Object["align"]; hasAlign {
			if alignVal.Kind != protocol.A2UIKindString ||
				(alignVal.Str != "start" && alignVal.Str != "center" && alignVal.Str != "end") {
				return validationErr("组件 %q（Table）的 columns[%d].align 仅支持 start / center / end。", id, idx)
			}
		}
	}
	rowsVal, exists := comp["rows"]
	if !exists {
		return validationErr("组件 %q（Table）缺少 rows 字段。", id)
	}
	if isDataBinding(rowsVal) {
		return nil
	}
	if rowsVal.Kind != protocol.A2UIKindArray {
		return validationErr("组件 %q（Table）的 rows 必须为对象数组或数据绑定。", id)
	}
	for idx, row := range rowsVal.Array {
		if row.Kind != protocol.A2UIKindObject {
			return validationErr("组件 %q（Table）的 rows[%d] 必须为对象。", id, idx)
		}
	}
	return nil
}

func validateChart(id string, comp map[string]protocol.A2UIValue) error {
	chartType, ok := stringProp(comp, "type")
	if !ok || (chartType != "bar" && chartType != "line" && chartType != "pie") {
		return validationErr("组件 %q（Chart）的 type 仅支持 bar / line / pie。", id)
	}
	if titleVal, hasTitle := comp["title"]; hasTitle && !isDynamicString(titleVal) {
		return validationErr("组件 %q（Chart）的 title 必须为字符串或数据绑定。", id)
	}
	dataVal, exists := comp["chartData"]
	if !exists {
		return validationErr("组件 %q（Chart）缺少 chartData 字段。", id)
	}
	if isDataBinding(dataVal) {
		return nil
	}
	if dataVal.Kind != protocol.A2UIKindArray {
		return validationErr("组件 %q（Chart）的 chartData 必须为数据点数组或数据绑定。", id)
	}
	for idx, pt := range dataVal.Array {
		if pt.Kind != protocol.A2UIKindObject {
			return validationErr("组件 %q（Chart）的 chartData[%d] 必须为对象。", id, idx)
		}
		if _, ok := stringProp(pt.Object, "label"); !ok {
			return validationErr("组件 %q（Chart）的 chartData[%d] 缺少字符串 label。", id, idx)
		}
		if _, ok := asFloat(pt.Object["value"]); !ok {
			return validationErr("组件 %q（Chart）的 chartData[%d] 缺少数值 value。", id, idx)
		}
		if seriesVal, hasSeries := pt.Object["series"]; hasSeries && seriesVal.Kind != protocol.A2UIKindString {
			return validationErr("组件 %q（Chart）的 chartData[%d].series 必须为字符串。", id, idx)
		}
	}
	return nil
}

func extractIDList(compID, field string, items []protocol.A2UIValue) ([]string, error) {
	refs := make([]string, 0, len(items))
	for idx, item := range items {
		if item.Kind != protocol.A2UIKindString || strings.TrimSpace(item.Str) == "" {
			return nil, validationErr("组件 %q 的 %s[%d] 必须为非空组件 ID 字符串。", compID, field, idx)
		}
		refs = append(refs, item.Str)
	}
	return refs, nil
}

func stringProp(m map[string]protocol.A2UIValue, key string) (string, bool) {
	if m == nil {
		return "", false
	}
	v, ok := m[key]
	if !ok || v.Kind != protocol.A2UIKindString {
		return "", false
	}
	return v.Str, true
}

func isDataBinding(v protocol.A2UIValue) bool {
	if v.Kind != protocol.A2UIKindObject || len(v.Object) != 1 {
		return false
	}
	if p, ok := v.Object["@path"]; ok && p.Kind == protocol.A2UIKindString && p.Str != "" {
		return true
	}
	if p, ok := v.Object["path"]; ok && p.Kind == protocol.A2UIKindString && p.Str != "" {
		return true
	}
	return false
}

func isDynamicString(v protocol.A2UIValue) bool {
	return v.Kind == protocol.A2UIKindString || isDataBinding(v)
}

func isDynamicBool(v protocol.A2UIValue) bool {
	return v.Kind == protocol.A2UIKindBool || isDataBinding(v)
}

func isDynamicNumber(v protocol.A2UIValue) bool {
	if v.Kind == protocol.A2UIKindInt || v.Kind == protocol.A2UIKindFloat {
		return true
	}
	return isDataBinding(v)
}

func isChoiceValue(v protocol.A2UIValue) bool {
	if v.Kind == protocol.A2UIKindString || isDataBinding(v) {
		return true
	}
	if v.Kind == protocol.A2UIKindArray {
		for _, item := range v.Array {
			if item.Kind != protocol.A2UIKindString {
				return false
			}
		}
		return true
	}
	return false
}

func asFloat(v protocol.A2UIValue) (float64, bool) {
	switch v.Kind {
	case protocol.A2UIKindInt:
		return float64(v.Int), true
	case protocol.A2UIKindFloat:
		return v.Float, true
	default:
		return 0, false
	}
}

func cloneComponents(components []map[string]protocol.A2UIValue) []map[string]protocol.A2UIValue {
	out := make([]map[string]protocol.A2UIValue, len(components))
	for i, comp := range components {
		out[i] = cloneComponentMap(comp)
	}
	return out
}

func cloneComponentMap(comp map[string]protocol.A2UIValue) map[string]protocol.A2UIValue {
	if comp == nil {
		return nil
	}
	out := make(map[string]protocol.A2UIValue, len(comp))
	for k, v := range comp {
		out[k] = v
	}
	return out
}
