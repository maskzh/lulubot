package im

import (
	"encoding/json"
	"fmt"
	"math"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// A2UI 转译飞书 Card 2.0 协议与回调键常量。
const (
	// FeishuCardSchemaVersion 飞书交互卡片协议版本。
	FeishuCardSchemaVersion = "2.0"
	// CallbackKeySurfaceID 回调 value 键：对应 LuluBot BotSurface ID。
	CallbackKeySurfaceID = "lulubot_surface_id"
	// CallbackKeyBotID 回调 value 键：所属 Bot ID。
	CallbackKeyBotID = "lulubot_bot_id"
	// CallbackKeyAction 回调 value 键：用户触发的动作名称。
	CallbackKeyAction = "lulubot_action"
	// CallbackKeyMode 回调 value 键：卡片交互模式（blocking / interactive）。
	CallbackKeyMode = "lulubot_mode"
	// CallbackKeyContext 回调 value 键：按钮附带的静态上下文载荷。
	CallbackKeyContext = "lulubot_context"
	// FeishuFormName 自动包装表单容器的默认名称。
	FeishuFormName = "lulubot_form"
	// a2uiRootComponentID A2UI 组件树约定的根组件 ID。
	a2uiRootComponentID = "root"
	// feishuTablePageSize 飞书表格单页展示行数。
	feishuTablePageSize = 10
	// a2uiTableComponentName LuluBot 扩展表格组件名。
	a2uiTableComponentName = "Table"
	// a2uiChartComponentName LuluBot 扩展图表组件名。
	a2uiChartComponentName = "Chart"
)

// TranslateA2UIToObject 将 BotSurface 转译为飞书 Card JSON 2.0 字典（可选传入已上传本地图片的「原始 url -> image_key」映射）。
func TranslateA2UIToObject(surface protocol.BotSurface, resolvedImageKeys map[string]string) map[string]any {
	componentsByID := make(map[string]map[string]protocol.A2UIValue, len(surface.Components))
	for _, comp := range surface.Components {
		if idVal, ok := comp["id"]; ok && idVal.Kind == protocol.A2UIKindString && idVal.Str != "" {
			componentsByID[idVal.Str] = comp
		}
	}

	status := surface.Status
	if status == "" {
		status = protocol.SurfaceStatusActive
	}
	isReadOnly := status != protocol.SurfaceStatusActive
	dataModel := surface.Data
	if dataModel == nil {
		dataModel = map[string]protocol.A2UIValue{}
	}

	scan := scanA2UITree(a2uiRootComponentID, componentsByID)
	shouldWrapForm := !isReadOnly && scan.hasInputs
	submitButtonID := ""
	if shouldWrapForm {
		submitButtonID = scan.submitButtonID()
	}

	tc := &a2uiTranslationContext{
		surface:           surface,
		componentsByID:    componentsByID,
		dataModel:         dataModel,
		isReadOnly:        isReadOnly,
		submitButtonID:    submitButtonID,
		resolvedImageKeys: resolvedImageKeys,
		visited:           make(map[string]struct{}),
	}

	elements := tc.translateComponent(a2uiRootComponentID, false)

	if isReadOnly {
		if len(elements) > 0 {
			elements = append(elements, map[string]any{"tag": "hr"})
		}
		var statusText string
		switch status {
		case protocol.SurfaceStatusResolved:
			if surface.LastAction != nil && surface.LastAction.Name != "" {
				statusText = fmt.Sprintf("✅ 已提交（%s）", surface.LastAction.Name)
			} else {
				statusText = "✅ 已提交"
			}
		case protocol.SurfaceStatusDismissed:
			statusText = "已取消"
		}
		if statusText != "" {
			elements = append(elements, map[string]any{
				"tag":     "markdown",
				"content": statusText,
			})
		}
	}

	var bodyElements []map[string]any
	if shouldWrapForm {
		if elements == nil {
			elements = []map[string]any{}
		}
		bodyElements = []map[string]any{
			{
				"tag":      "form",
				"name":     FeishuFormName,
				"elements": elements,
			},
		}
	} else {
		bodyElements = elements
	}
	if bodyElements == nil {
		bodyElements = []map[string]any{}
	}

	// 任务回复结论并进卡片：放在最上面，与桌面端「结论在上、卡片在下」一致。
	if surface.IMReplyText != nil {
		if replyText := strings.TrimSpace(*surface.IMReplyText); replyText != "" {
			prefix := []map[string]any{
				{"tag": "markdown", "content": replyText},
				{"tag": "hr"},
			}
			bodyElements = append(prefix, bodyElements...)
		}
	}

	card := map[string]any{
		"schema": FeishuCardSchemaVersion,
		"config": map[string]any{
			"wide_screen_mode": true,
			"update_multi":     true,
		},
		"body": map[string]any{
			"elements": bodyElements,
		},
	}

	if surface.Title != nil {
		if title := strings.TrimSpace(*surface.Title); title != "" {
			template := "blue"
			switch status {
			case protocol.SurfaceStatusResolved:
				template = "green"
			case protocol.SurfaceStatusDismissed:
				template = "grey"
			}
			card["header"] = map[string]any{
				"title": map[string]any{
					"tag":     "plain_text",
					"content": title,
				},
				"template": template,
			}
		}
	}

	return card
}

// TranslateA2UIToData 将 BotSurface 转译为飞书 Card JSON 2.0 字节切片。
func TranslateA2UIToData(surface protocol.BotSurface, resolvedImageKeys map[string]string) ([]byte, error) {
	return json.Marshal(TranslateA2UIToObject(surface, resolvedImageKeys))
}

// TranslateA2UIToJSON 将 BotSurface 转译为飞书 Card JSON 2.0 JSON 字符串。
func TranslateA2UIToJSON(surface protocol.BotSurface, resolvedImageKeys map[string]string) (string, error) {
	data, err := TranslateA2UIToData(surface, resolvedImageKeys)
	if err != nil {
		return "", err
	}
	return string(data), nil
}

// ExtractSurfaceImageURLs 提取 BotSurface 中所有 Image 组件解析后的原始 url 字符串（支持 @path 绑定）。
func ExtractSurfaceImageURLs(surface protocol.BotSurface) []string {
	dataModel := surface.Data
	if dataModel == nil {
		dataModel = map[string]protocol.A2UIValue{}
	}
	var urls []string
	for _, comp := range surface.Components {
		compType, ok := comp["component"]
		if !ok || compType.Kind != protocol.A2UIKindString || compType.Str != "Image" {
			continue
		}
		raw, ok := resolveA2UIStringInData(comp["url"], dataModel)
		if !ok {
			continue
		}
		if trimmed := strings.TrimSpace(raw); trimmed != "" {
			urls = append(urls, trimmed)
		}
	}
	return urls
}

type a2uiTreeScanResult struct {
	hasInputs             bool
	primaryActionButtonID string
	firstActionButtonID   string
}

func (r a2uiTreeScanResult) submitButtonID() string {
	if r.primaryActionButtonID != "" {
		return r.primaryActionButtonID
	}
	return r.firstActionButtonID
}

func scanA2UITree(rootID string, componentsByID map[string]map[string]protocol.A2UIValue) a2uiTreeScanResult {
	var res a2uiTreeScanResult
	visited := make(map[string]struct{})
	scanA2UINode(rootID, componentsByID, visited, &res)
	return res
}

func isA2UIInputComponent(compType string) bool {
	switch compType {
	case "TextField", "CheckBox", "ChoicePicker", "DateTimeInput":
		return true
	default:
		return false
	}
}

func scanA2UINode(
	id string,
	componentsByID map[string]map[string]protocol.A2UIValue,
	visited map[string]struct{},
	res *a2uiTreeScanResult,
) {
	if _, seen := visited[id]; seen {
		return
	}
	comp, exists := componentsByID[id]
	if !exists {
		return
	}
	visited[id] = struct{}{}

	typeVal, ok := comp["component"]
	if !ok || typeVal.Kind != protocol.A2UIKindString {
		return
	}
	compType := typeVal.Str
	if isA2UIInputComponent(compType) {
		res.hasInputs = true
	}
	if compType == "Button" && extractA2UIActionName(comp) != "" {
		if res.firstActionButtonID == "" {
			res.firstActionButtonID = id
		}
		if v, ok := comp["variant"]; ok && v.Kind == protocol.A2UIKindString && v.Str == "primary" && res.primaryActionButtonID == "" {
			res.primaryActionButtonID = id
		}
	}
	for _, childID := range a2uiChildIDs(comp) {
		scanA2UINode(childID, componentsByID, visited, res)
	}
}

type a2uiTranslationContext struct {
	surface           protocol.BotSurface
	componentsByID    map[string]map[string]protocol.A2UIValue
	dataModel         map[string]protocol.A2UIValue
	isReadOnly        bool
	submitButtonID    string
	resolvedImageKeys map[string]string
	visited           map[string]struct{}
}

func (c *a2uiTranslationContext) translateComponent(id string, insideColumnSet bool) []map[string]any {
	if _, seen := c.visited[id]; seen {
		return nil
	}
	comp, exists := c.componentsByID[id]
	if !exists {
		return nil
	}
	c.visited[id] = struct{}{}

	typeVal, ok := comp["component"]
	if !ok || typeVal.Kind != protocol.A2UIKindString {
		return nil
	}

	switch typeVal.Str {
	case "Text":
		return c.translateText(comp)
	case "Divider":
		return []map[string]any{{"tag": "hr"}}
	case "Column":
		return c.translateColumn(comp, insideColumnSet)
	case "Row":
		return c.translateRow(comp, insideColumnSet)
	case "Card":
		return c.translateCard(comp, insideColumnSet)
	case "Image":
		return c.translateImage(comp)
	case "TextField":
		return c.translateTextField(comp, id)
	case "CheckBox":
		return c.translateCheckBox(comp, id)
	case "ChoicePicker":
		return c.translateChoicePicker(comp, id)
	case "DateTimeInput":
		return c.translateDateTimeInput(comp, id)
	case "Button":
		return c.translateButton(comp, id)
	case a2uiTableComponentName:
		return c.translateTable(comp)
	case a2uiChartComponentName:
		return c.translateChart(comp)
	default:
		return nil
	}
}

func (c *a2uiTranslationContext) translateText(comp map[string]protocol.A2UIValue) []map[string]any {
	text, _ := c.resolveString(comp["text"])
	if text == "" {
		return nil
	}
	variant, _ := c.resolveString(comp["variant"])
	var content string
	switch variant {
	case "h1":
		content = "# " + text
	case "h2":
		content = "## " + text
	case "h3":
		content = "### " + text
	case "h4":
		content = "#### " + text
	case "h5":
		content = "##### " + text
	case "caption":
		content = "<font color='grey'>" + text + "</font>"
	default:
		content = text
	}
	return []map[string]any{{"tag": "markdown", "content": content}}
}

func (c *a2uiTranslationContext) translateColumn(comp map[string]protocol.A2UIValue, insideColumnSet bool) []map[string]any {
	var result []map[string]any
	for _, childID := range a2uiChildIDs(comp) {
		result = append(result, c.translateComponent(childID, insideColumnSet)...)
	}
	return result
}

func (c *a2uiTranslationContext) translateRow(comp map[string]protocol.A2UIValue, insideColumnSet bool) []map[string]any {
	children := a2uiChildIDs(comp)
	if len(children) == 0 {
		return nil
	}
	// 飞书 Card 2.0 不支持 column_set 嵌套，嵌套时降级为纵向平铺。
	if insideColumnSet {
		return c.translateColumn(comp, true)
	}
	var columns []map[string]any
	for _, childID := range children {
		childElems := c.translateComponent(childID, true)
		if len(childElems) == 0 {
			continue
		}
		columns = append(columns, map[string]any{
			"tag":      "column",
			"width":    "weighted",
			"weight":   1,
			"elements": childElems,
		})
	}
	if len(columns) == 0 {
		return nil
	}
	return []map[string]any{
		{
			"tag":       "column_set",
			"flex_mode": "none",
			"columns":   columns,
		},
	}
}

func (c *a2uiTranslationContext) translateCard(comp map[string]protocol.A2UIValue, insideColumnSet bool) []map[string]any {
	var result []map[string]any
	for _, childID := range a2uiChildIDs(comp) {
		result = append(result, c.translateComponent(childID, insideColumnSet)...)
	}
	return result
}

func (c *a2uiTranslationContext) translateImage(comp map[string]protocol.A2UIValue) []map[string]any {
	rawURL, _ := c.resolveString(comp["url"])
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return nil
	}
	resolvedURL := rawURL
	if mapped, ok := c.resolvedImageKeys[rawURL]; ok && mapped != "" {
		resolvedURL = mapped
	}
	alt, _ := c.resolveString(comp["alt"])
	if strings.HasPrefix(resolvedURL, feishuImageKeyPrefix) {
		return []map[string]any{
			{
				"tag":     "img",
				"img_key": resolvedURL,
				"alt": map[string]any{
					"tag":     "plain_text",
					"content": alt,
				},
			},
		}
	}
	linkTitle := alt
	if linkTitle == "" {
		linkTitle = "查看图片"
	}
	return []map[string]any{
		{
			"tag":     "markdown",
			"content": fmt.Sprintf("[%s](%s)", linkTitle, resolvedURL),
		},
	}
}

func (c *a2uiTranslationContext) translateTextField(comp map[string]protocol.A2UIValue, id string) []map[string]any {
	label, _ := c.resolveString(comp["label"])
	valProp, hasVal := comp["value"]
	valueKey := "value"
	if !hasVal {
		valProp = comp["text"]
		valueKey = "text"
	}
	value, _ := c.resolveString(valProp)
	if c.isReadOnly {
		display := value
		if display == "" {
			display = "（未填写）"
		}
		content := display
		if label != "" {
			content = "**" + label + "**：" + display
		}
		return []map[string]any{{"tag": "markdown", "content": content}}
	}

	name := c.fieldName(comp, valueKey, id)
	variant, _ := c.resolveString(comp["variant"])
	placeholder, hasPlaceholder := c.resolveString(comp["placeholder"])
	if !hasPlaceholder {
		if label == "" {
			placeholder = "请输入"
		} else {
			placeholder = "请输入" + label
		}
	}

	inputType := "text"
	if variant == "longText" {
		inputType = "multiline_text"
	}
	elem := map[string]any{
		"tag":        "input",
		"name":       name,
		"input_type": inputType,
		"placeholder": map[string]any{
			"tag":     "plain_text",
			"content": placeholder,
		},
	}
	if label != "" {
		elem["label"] = map[string]any{
			"tag":     "plain_text",
			"content": label,
		}
	}
	if value != "" {
		elem["default_value"] = value
	}
	return []map[string]any{elem}
}

func (c *a2uiTranslationContext) translateCheckBox(comp map[string]protocol.A2UIValue, id string) []map[string]any {
	label, _ := c.resolveString(comp["label"])
	checked, _ := c.resolveBool(comp["value"])
	if c.isReadOnly {
		mark := "☐"
		if checked {
			mark = "☑"
		}
		return []map[string]any{{"tag": "markdown", "content": mark + " " + label}}
	}
	name := c.fieldName(comp, "value", id)
	return []map[string]any{
		{
			"tag":     "checker",
			"name":    name,
			"checked": checked,
			"text": map[string]any{
				"tag":     "plain_text",
				"content": label,
			},
		},
	}
}

type choiceOption struct {
	label string
	value string
}

func (c *a2uiTranslationContext) translateChoicePicker(comp map[string]protocol.A2UIValue, id string) []map[string]any {
	label, _ := c.resolveString(comp["label"])
	variant, ok := c.resolveString(comp["variant"])
	if !ok || variant == "" {
		variant = "mutuallyExclusive"
	}
	isMulti := variant == "multipleSelection"
	options := c.extractOptions(comp["options"])
	selected := c.resolveStringArray(comp["value"])

	if c.isReadOnly {
		labelByValue := make(map[string]string, len(options))
		for _, opt := range options {
			labelByValue[opt.value] = opt.label
		}
		displayValues := make([]string, 0, len(selected))
		for _, v := range selected {
			if l, exists := labelByValue[v]; exists {
				displayValues = append(displayValues, l)
			} else {
				displayValues = append(displayValues, v)
			}
		}
		joined := "（未选择）"
		if len(displayValues) > 0 {
			joined = strings.Join(displayValues, "、")
		}
		content := joined
		if label != "" {
			content = "**" + label + "**：" + joined
		}
		return []map[string]any{{"tag": "markdown", "content": content}}
	}

	name := c.fieldName(comp, "value", id)
	feishuOptions := make([]map[string]any, 0, len(options))
	for _, opt := range options {
		feishuOptions = append(feishuOptions, map[string]any{
			"text": map[string]any{
				"tag":     "plain_text",
				"content": opt.label,
			},
			"value": opt.value,
		})
	}

	var result []map[string]any
	if label != "" {
		result = append(result, map[string]any{"tag": "markdown", "content": "**" + label + "**"})
	}

	tag := "select_static"
	if isMulti {
		tag = "multi_select_static"
	}
	placeholder := "请选择"
	if label != "" {
		placeholder = "请选择" + label
	}
	picker := map[string]any{
		"tag":  tag,
		"name": name,
		"placeholder": map[string]any{
			"tag":     "plain_text",
			"content": placeholder,
		},
		"options": feishuOptions,
	}
	if isMulti {
		if len(selected) > 0 {
			picker["selected_values"] = selected
		}
	} else if len(selected) > 0 {
		picker["initial_option"] = selected[0]
	}
	result = append(result, picker)
	return result
}

func (c *a2uiTranslationContext) translateDateTimeInput(comp map[string]protocol.A2UIValue, id string) []map[string]any {
	label, _ := c.resolveString(comp["label"])
	value, _ := c.resolveString(comp["value"])
	enableDate, hasDate := c.resolveBool(comp["enableDate"])
	if !hasDate {
		enableDate = true
	}
	enableTime, _ := c.resolveBool(comp["enableTime"])

	if c.isReadOnly {
		display := value
		if display == "" {
			display = "（未选择）"
		}
		content := display
		if label != "" {
			content = "**" + label + "**：" + display
		}
		return []map[string]any{{"tag": "markdown", "content": content}}
	}

	name := c.fieldName(comp, "value", id)
	var result []map[string]any
	if label != "" {
		result = append(result, map[string]any{"tag": "markdown", "content": "**" + label + "**"})
	}

	tag := "date_picker"
	initialKey := "initial_date"
	if enableDate && enableTime {
		tag = "picker_datetime"
		initialKey = "initial_datetime"
	} else if !enableDate && enableTime {
		tag = "picker_time"
		initialKey = "initial_time"
	}

	placeholder := "请选择时间"
	if label != "" {
		placeholder = "请选择" + label
	}
	picker := map[string]any{
		"tag":  tag,
		"name": name,
		"placeholder": map[string]any{
			"tag":     "plain_text",
			"content": placeholder,
		},
	}
	if value != "" {
		picker[initialKey] = value
	}
	result = append(result, picker)
	return result
}

func (c *a2uiTranslationContext) translateButton(comp map[string]protocol.A2UIValue, id string) []map[string]any {
	if c.isReadOnly {
		return nil
	}

	actionName := extractA2UIActionName(comp)
	buttonLabel := c.resolveButtonLabel(comp)
	if buttonLabel == "" {
		buttonLabel = actionName
	}
	if buttonLabel == "" {
		buttonLabel = "确定"
	}
	if actionName == "" {
		actionName = id
	}

	variant, _ := c.resolveString(comp["variant"])
	buttonType := "default"
	switch variant {
	case "primary":
		buttonType = "primary"
	case "danger", "destructive":
		buttonType = "danger"
	}

	mode := c.surface.Mode
	if mode == "" {
		mode = protocol.SurfaceModeInteractive
	}
	callbackValue := map[string]any{
		CallbackKeySurfaceID: c.surface.ID,
		CallbackKeyBotID:     c.surface.BotID,
		CallbackKeyAction:    actionName,
		CallbackKeyMode:      mode,
	}
	if staticCtx := c.extractStaticContext(comp); len(staticCtx) > 0 {
		callbackValue[CallbackKeyContext] = staticCtx
	}

	button := map[string]any{
		"tag": "button",
		"text": map[string]any{
			"tag":     "plain_text",
			"content": buttonLabel,
		},
		"type": buttonType,
		"behaviors": []map[string]any{
			{
				"type":  "callback",
				"value": callbackValue,
			},
		},
	}
	if id == c.submitButtonID {
		button["form_action_type"] = "submit"
		button["name"] = "submit_" + id
	}
	return []map[string]any{button}
}

// translateTable 将扩展 Table 组件转译为飞书 table 元素。
func (c *a2uiTranslationContext) translateTable(comp map[string]protocol.A2UIValue) []map[string]any {
	colsVal, ok := c.resolveValue(comp["columns"])
	if !ok || colsVal.Kind != protocol.A2UIKindArray {
		return nil
	}

	type tableCol struct {
		key   string
		label string
		align string
	}
	var parsedCols []tableCol
	for _, item := range colsVal.Array {
		if item.Kind != protocol.A2UIKindObject {
			continue
		}
		keyVal, ok := item.Object["key"]
		if !ok || keyVal.Kind != protocol.A2UIKindString {
			continue
		}
		label := keyVal.Str
		if lv, ok := item.Object["label"]; ok {
			if s, ok := a2uiDisplayText(lv); ok {
				label = s
			}
		}
		align := "left"
		if av, ok := item.Object["align"]; ok {
			if s, ok := a2uiDisplayText(av); ok {
				switch s {
				case "center":
					align = "center"
				case "end":
					align = "right"
				default:
					align = "left"
				}
			}
		}
		parsedCols = append(parsedCols, tableCol{key: keyVal.Str, label: label, align: align})
	}
	if len(parsedCols) == 0 {
		return nil
	}

	feishuCols := make([]map[string]any, 0, len(parsedCols))
	for i, col := range parsedCols {
		feishuCols = append(feishuCols, map[string]any{
			"name":             fmt.Sprintf("c%d", i),
			"display_name":     col.label,
			"data_type":        "text",
			"horizontal_align": col.align,
		})
	}

	feishuRows := []map[string]any{}
	if rowsVal, ok := c.resolveValue(comp["rows"]); ok && rowsVal.Kind == protocol.A2UIKindArray {
		for _, item := range rowsVal.Array {
			if item.Kind != protocol.A2UIKindObject {
				continue
			}
			rowMap := make(map[string]any, len(parsedCols))
			for i, col := range parsedCols {
				cell := ""
				if cv, exists := item.Object[col.key]; exists {
					if s, ok := a2uiDisplayText(cv); ok {
						cell = s
					}
				}
				rowMap[fmt.Sprintf("c%d", i)] = cell
			}
			feishuRows = append(feishuRows, rowMap)
		}
	}

	return []map[string]any{
		{
			"tag":       "table",
			"page_size": feishuTablePageSize,
			"header_style": map[string]any{
				"bold":             true,
				"background_style": "grey",
			},
			"columns": feishuCols,
			"rows":    feishuRows,
		},
	}
}

// translateChart 将扩展 Chart 组件转译为飞书 chart（VChart 规格）。
func (c *a2uiTranslationContext) translateChart(comp map[string]protocol.A2UIValue) []map[string]any {
	typeVal, ok := c.resolveValue(comp["type"])
	if !ok {
		return nil
	}
	kind, ok := a2uiDisplayText(typeVal)
	if !ok || (kind != "bar" && kind != "line" && kind != "pie") {
		return nil
	}
	dataVal, ok := c.resolveValue(comp["chartData"])
	if !ok || dataVal.Kind != protocol.A2UIKindArray {
		return nil
	}

	type point struct {
		label  string
		value  float64
		series string
		hasSer bool
	}
	var points []point
	hasSeries := false
	for _, item := range dataVal.Array {
		if item.Kind != protocol.A2UIKindObject {
			continue
		}
		lv, ok := item.Object["label"]
		if !ok {
			continue
		}
		label, ok := a2uiDisplayText(lv)
		if !ok {
			continue
		}
		vv, ok := item.Object["value"]
		if !ok {
			continue
		}
		num, ok := a2uiNumberValue(vv)
		if !ok {
			continue
		}
		var ser string
		var hasSer bool
		if sv, exists := item.Object["series"]; exists {
			if s, ok := a2uiDisplayText(sv); ok {
				ser = s
				hasSer = true
				hasSeries = true
			}
		}
		points = append(points, point{label: label, value: num, series: ser, hasSer: hasSer})
	}
	if len(points) == 0 {
		return nil
	}

	values := make([]map[string]any, 0, len(points))
	for _, p := range points {
		row := map[string]any{
			"label": p.label,
			"value": p.value,
		}
		if p.hasSer {
			row["series"] = p.series
		}
		values = append(values, row)
	}

	spec := map[string]any{
		"type": kind,
		"data": map[string]any{"values": values},
	}
	switch kind {
	case "pie":
		spec["categoryField"] = "label"
		spec["valueField"] = "value"
		spec["legends"] = map[string]any{"visible": true}
	case "bar", "line":
		if hasSeries && kind == "bar" {
			spec["xField"] = []string{"label", "series"}
		} else {
			spec["xField"] = "label"
		}
		spec["yField"] = "value"
		if hasSeries {
			spec["seriesField"] = "series"
			spec["legends"] = map[string]any{"visible": true}
		}
	}
	if titleVal, ok := c.resolveValue(comp["title"]); ok {
		if title, ok := a2uiDisplayText(titleVal); ok && title != "" {
			spec["title"] = map[string]any{"text": title}
		}
	}
	return []map[string]any{
		{
			"tag":        "chart",
			"chart_spec": spec,
		},
	}
}

func (c *a2uiTranslationContext) resolveValue(val protocol.A2UIValue) (protocol.A2UIValue, bool) {
	if val.Kind == protocol.A2UIKindNull {
		return protocol.A2UIValue{}, false
	}
	if val.Kind == protocol.A2UIKindObject {
		if pathVal, ok := val.Object["@path"]; ok && pathVal.Kind == protocol.A2UIKindString {
			return lookupA2UIPath(pathVal.Str, c.dataModel)
		}
	}
	return val, true
}

func (c *a2uiTranslationContext) resolveString(val protocol.A2UIValue) (string, bool) {
	resolved, ok := c.resolveValue(val)
	if !ok {
		return "", false
	}
	return a2uiScalarString(resolved)
}

func (c *a2uiTranslationContext) resolveBool(val protocol.A2UIValue) (bool, bool) {
	resolved, ok := c.resolveValue(val)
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

func (c *a2uiTranslationContext) resolveStringArray(val protocol.A2UIValue) []string {
	resolved, ok := c.resolveValue(val)
	if !ok {
		return nil
	}
	switch resolved.Kind {
	case protocol.A2UIKindArray:
		out := make([]string, 0, len(resolved.Array))
		for _, item := range resolved.Array {
			if s, ok := a2uiScalarString(item); ok {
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

func (c *a2uiTranslationContext) resolveButtonLabel(comp map[string]protocol.A2UIValue) string {
	if childVal, ok := comp["child"]; ok && childVal.Kind == protocol.A2UIKindString {
		if childComp, exists := c.componentsByID[childVal.Str]; exists {
			if text, ok := c.resolveString(childComp["text"]); ok && text != "" {
				return text
			}
		}
	}
	if label, ok := c.resolveString(comp["label"]); ok && label != "" {
		return label
	}
	return ""
}

func (c *a2uiTranslationContext) extractOptions(val protocol.A2UIValue) []choiceOption {
	if val.Kind != protocol.A2UIKindArray {
		return nil
	}
	out := make([]choiceOption, 0, len(val.Array))
	for _, item := range val.Array {
		if item.Kind != protocol.A2UIKindObject {
			continue
		}
		optVal, _ := c.resolveString(item.Object["value"])
		if optVal == "" {
			continue
		}
		optLabel, ok := c.resolveString(item.Object["label"])
		if !ok || optLabel == "" {
			optLabel = optVal
		}
		out = append(out, choiceOption{label: optLabel, value: optVal})
	}
	return out
}

func (c *a2uiTranslationContext) extractStaticContext(comp map[string]protocol.A2UIValue) map[string]any {
	actionVal, ok := comp["action"]
	if !ok || actionVal.Kind != protocol.A2UIKindObject {
		return nil
	}
	var rawCtx map[string]protocol.A2UIValue
	if eventVal, ok := actionVal.Object["event"]; ok && eventVal.Kind == protocol.A2UIKindObject {
		if ctxVal, ok := eventVal.Object["context"]; ok && ctxVal.Kind == protocol.A2UIKindObject {
			rawCtx = ctxVal.Object
		}
	}
	if rawCtx == nil {
		if ctxVal, ok := actionVal.Object["context"]; ok && ctxVal.Kind == protocol.A2UIKindObject {
			rawCtx = ctxVal.Object
		}
	}
	if len(rawCtx) == 0 {
		return nil
	}
	resolved := make(map[string]any, len(rawCtx))
	for k, v := range rawCtx {
		if rv, ok := c.resolveValue(v); ok {
			if obj, ok := a2uiToAny(rv); ok {
				resolved[k] = obj
			}
		}
	}
	return resolved
}

func (c *a2uiTranslationContext) fieldName(comp map[string]protocol.A2UIValue, valueKey, fallbackID string) string {
	if val, ok := comp[valueKey]; ok && val.Kind == protocol.A2UIKindObject {
		if pathVal, ok := val.Object["@path"]; ok && pathVal.Kind == protocol.A2UIKindString {
			if normalized := strings.Trim(pathVal.Str, "/"); normalized != "" {
				return normalized
			}
		}
	}
	return fallbackID
}

func resolveA2UIStringInData(val protocol.A2UIValue, dataModel map[string]protocol.A2UIValue) (string, bool) {
	if val.Kind == protocol.A2UIKindNull {
		return "", false
	}
	resolved := val
	if val.Kind == protocol.A2UIKindObject {
		if pathVal, ok := val.Object["@path"]; ok && pathVal.Kind == protocol.A2UIKindString {
			var found bool
			resolved, found = lookupA2UIPath(pathVal.Str, dataModel)
			if !found {
				return "", false
			}
		}
	}
	return a2uiScalarString(resolved)
}

func lookupA2UIPath(path string, root map[string]protocol.A2UIValue) (protocol.A2UIValue, bool) {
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

func a2uiChildIDs(comp map[string]protocol.A2UIValue) []string {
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

func extractA2UIActionName(comp map[string]protocol.A2UIValue) string {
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

func a2uiScalarString(v protocol.A2UIValue) (string, bool) {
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

func a2uiDisplayText(v protocol.A2UIValue) (string, bool) {
	switch v.Kind {
	case protocol.A2UIKindString:
		return v.Str, true
	case protocol.A2UIKindInt:
		return strconv.FormatInt(v.Int, 10), true
	case protocol.A2UIKindFloat:
		if math.Round(v.Float) == v.Float && math.Abs(v.Float) < 1e15 {
			return strconv.FormatInt(int64(v.Float), 10), true
		}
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

func a2uiNumberValue(v protocol.A2UIValue) (float64, bool) {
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

func a2uiToAny(v protocol.A2UIValue) (any, bool) {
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
			if converted, ok := a2uiToAny(item); ok {
				out = append(out, converted)
			}
		}
		return out, true
	case protocol.A2UIKindObject:
		out := make(map[string]any, len(v.Object))
		for k, val := range v.Object {
			if converted, ok := a2uiToAny(val); ok {
				out[k] = converted
			}
		}
		return out, true
	default:
		return nil, false
	}
}
