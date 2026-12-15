package im

import (
	"bytes"
	"encoding/json"
	"fmt"
	"sort"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 飞书事件类型常量。
const (
	// FeishuEventMessageReceive 飞书入站消息事件类型。
	FeishuEventMessageReceive = "im.message.receive_v1"
	// FeishuEventCardAction 飞书交互卡片回调事件类型。
	FeishuEventCardAction = "card.action.trigger"
)

// FeishuFileAttachment 飞书文件/音视频消息附件元信息。
type FeishuFileAttachment struct {
	FileKey  string
	FileName string
	Kind     string
}

// FeishuParsedMessage 解析后的飞书入站消息原始结构（下载资源前的纯数据，便于单测）。
type FeishuParsedMessage struct {
	EventID   string
	MessageID string
	ChatID    string
	ChatType  string
	SenderID  string
	Text      string
	ImageKeys []string
	Files     []FeishuFileAttachment
}

// ParseFeishuMessageEvent 解析飞书入站消息事件；忽略非消息事件、应用自发消息以及不符合渠道策略的消息。
func ParseFeishuMessageEvent(eventData []byte, botOpenID string, policy protocol.IMChannelPolicy) (*FeishuParsedMessage, bool) {
	root, ok := decodeJSONObject(eventData)
	if !ok {
		return nil, false
	}
	header := mapAt(root, "header")
	if stringAt(header, "event_type") != FeishuEventMessageReceive {
		return nil, false
	}
	event := mapAt(root, "event")
	message := mapAt(event, "message")
	if event == nil || message == nil {
		return nil, false
	}

	sender := mapAt(event, "sender")
	// 忽略应用/机器人发出的消息，避免循环触发。
	if stringAt(sender, "sender_type") == "app" {
		return nil, false
	}

	messageID := stringAt(message, "message_id")
	chatID := stringAt(message, "chat_id")
	if messageID == "" || chatID == "" {
		return nil, false
	}

	chatType := ChatTypeDirect
	if stringAt(message, "chat_type") == "group" {
		chatType = ChatTypeGroup
	}

	mentions := sliceOfMapsAt(message, "mentions")
	if chatType == ChatTypeGroup {
		if policy.ChatScope != ChatScopeDirectAndGroupMention {
			return nil, false
		}
		if !isFeishuBotMentioned(mentions, botOpenID) {
			return nil, false
		}
	}

	messageType := stringAt(message, "message_type")
	rawContent := stringAt(message, "content")
	rawText, rawImages, files := extractFeishuMessageContent(messageType, rawContent)

	cleanedText := strings.TrimSpace(stripFeishuMentionPlaceholders(rawText, mentions))
	var imageKeys []string
	if policy.ReceiveImages {
		imageKeys = rawImages
	}

	if cleanedText == "" && len(imageKeys) == 0 && len(files) == 0 {
		return nil, false
	}

	senderIDMap := mapAt(sender, "sender_id")
	senderID := stringAt(senderIDMap, "open_id")
	if senderID == "" {
		senderID = stringAt(senderIDMap, "user_id")
	}

	return &FeishuParsedMessage{
		EventID:   stringAt(header, "event_id"),
		MessageID: messageID,
		ChatID:    chatID,
		ChatType:  chatType,
		SenderID:  senderID,
		Text:      cleanedText,
		ImageKeys: imageKeys,
		Files:     files,
	}, true
}

// IsFeishuCardActionEvent 判断事件载荷是否为飞书卡片交互回调（card.action.trigger）。
func IsFeishuCardActionEvent(eventData []byte) bool {
	root, ok := decodeJSONObject(eventData)
	if !ok {
		return false
	}
	header := mapAt(root, "header")
	return stringAt(header, "event_type") == FeishuEventCardAction
}

// ParseFeishuCardAction 解析飞书长连接卡片回调（card.action.trigger），提取按钮载荷与表单值并还原为标准 A2UI 数据字典。
func ParseFeishuCardAction(eventData []byte, channelID string) (*CardActionEvent, bool) {
	root, ok := decodeJSONObject(eventData)
	if !ok {
		return nil, false
	}
	header := mapAt(root, "header")
	if stringAt(header, "event_type") != FeishuEventCardAction {
		return nil, false
	}
	event := mapAt(root, "event")
	action := mapAt(event, "action")
	value := mapAt(action, "value")
	if value == nil {
		return nil, false
	}

	surfaceID := stringAt(value, CallbackKeySurfaceID)
	botID := stringAt(value, CallbackKeyBotID)
	actionName := stringAt(value, CallbackKeyAction)
	if surfaceID == "" || botID == "" || actionName == "" {
		return nil, false
	}

	mode := stringAt(value, CallbackKeyMode)
	if mode != protocol.SurfaceModeBlocking && mode != protocol.SurfaceModeInteractive {
		mode = ""
	}

	var ctxMap map[string]protocol.A2UIValue
	if rawCtx := mapAt(value, CallbackKeyContext); len(rawCtx) > 0 {
		if converted := anyToA2UIValue(rawCtx); converted.Kind == protocol.A2UIKindObject && len(converted.Object) > 0 {
			ctxMap = converted.Object
		}
	}

	var formData map[string]protocol.A2UIValue
	if rawForm := mapAt(action, "form_value"); len(rawForm) > 0 {
		restored := restoreFeishuFormData(rawForm)
		if len(restored) > 0 {
			formData = restored
		}
	}

	eventCtx := mapAt(event, "context")
	messageID := stringAt(eventCtx, "open_message_id")
	if messageID == "" {
		messageID = stringAt(event, "open_message_id")
	}
	chatID := stringAt(eventCtx, "open_chat_id")
	if chatID == "" {
		chatID = stringAt(event, "open_chat_id")
	}
	operator := mapAt(event, "operator")
	operatorOpenID := stringAt(operator, "open_id")
	if operatorOpenID == "" {
		operatorOpenID = stringAt(operator, "user_id")
	}

	return &CardActionEvent{
		ChannelID:      channelID,
		ChannelKind:    ChannelKindFeishu,
		SurfaceID:      surfaceID,
		BotID:          botID,
		ActionName:     actionName,
		Mode:           mode,
		Context:        ctxMap,
		FormData:       formData,
		MessageID:      messageID,
		ChatID:         chatID,
		OperatorOpenID: operatorOpenID,
	}, true
}

// EncodeFeishuCardActionResponse 将 CardActionResponse 编码为飞书卡片回调 ACK 的业务响应 JSON（含 toast 与可选 raw card 2.0）。
func EncodeFeishuCardActionResponse(resp CardActionResponse) ([]byte, error) {
	toastType := resp.ToastType
	if toastType == "" {
		toastType = "info"
	}
	payload := map[string]any{
		"toast": map[string]any{
			"type":    toastType,
			"content": resp.ToastContent,
		},
	}
	if resp.UpdatedSurface != nil {
		payload["card"] = map[string]any{
			"type": "raw",
			"data": TranslateA2UIToObject(*resp.UpdatedSurface, nil),
		}
	}
	return json.Marshal(payload)
}

// restoreFeishuFormData 将飞书 form_value 扁平字典还原为标准 A2UI 数据字典（支持 "a/b" 路径展开为嵌套对象）。
func restoreFeishuFormData(formValue map[string]any) map[string]protocol.A2UIValue {
	root := make(map[string]protocol.A2UIValue)
	for rawKey, rawVal := range formValue {
		converted := anyToA2UIValue(rawVal)
		parts := strings.Split(rawKey, "/")
		segments := make([]string, 0, len(parts))
		for _, p := range parts {
			if p != "" {
				segments = append(segments, p)
			}
		}
		if len(segments) == 0 {
			continue
		}
		insertA2UIValue(converted, segments, root)
	}
	return root
}

func insertA2UIValue(val protocol.A2UIValue, segments []string, dict map[string]protocol.A2UIValue) {
	head := segments[0]
	if len(segments) == 1 {
		dict[head] = val
		return
	}
	var child map[string]protocol.A2UIValue
	if existing, ok := dict[head]; ok && existing.Kind == protocol.A2UIKindObject {
		child = existing.Object
	} else {
		child = make(map[string]protocol.A2UIValue)
	}
	insertA2UIValue(val, segments[1:], child)
	dict[head] = protocol.A2UIObject(child)
}

func anyToA2UIValue(v any) protocol.A2UIValue {
	switch x := v.(type) {
	case nil:
		return protocol.A2UINull()
	case bool:
		return protocol.A2UIBool(x)
	case json.Number:
		raw := x.String()
		if !strings.ContainsAny(raw, ".eE") {
			if i, err := strconv.ParseInt(raw, 10, 64); err == nil {
				return protocol.A2UIInt(i)
			}
		}
		if f, err := strconv.ParseFloat(raw, 64); err == nil {
			return protocol.A2UIFloat(f)
		}
		return protocol.A2UIString(raw)
	case float64:
		return protocol.A2UIFloat(x)
	case int:
		return protocol.A2UIInt(int64(x))
	case int64:
		return protocol.A2UIInt(x)
	case string:
		return protocol.A2UIString(x)
	case []any:
		arr := make([]protocol.A2UIValue, 0, len(x))
		for _, item := range x {
			arr = append(arr, anyToA2UIValue(item))
		}
		return protocol.A2UIArray(arr...)
	case map[string]any:
		obj := make(map[string]protocol.A2UIValue, len(x))
		for k, val := range x {
			obj[k] = anyToA2UIValue(val)
		}
		return protocol.A2UIObject(obj)
	default:
		return protocol.A2UIString(fmt.Sprint(v))
	}
}

func isFeishuBotMentioned(mentions []map[string]any, botOpenID string) bool {
	if len(mentions) == 0 {
		return false
	}
	if botOpenID == "" {
		return true
	}
	for _, m := range mentions {
		idMap := mapAt(m, "id")
		if stringAt(idMap, "open_id") == botOpenID {
			return true
		}
	}
	return false
}

func stripFeishuMentionPlaceholders(text string, mentions []map[string]any) string {
	result := text
	for _, m := range mentions {
		if key := stringAt(m, "key"); key != "" {
			result = strings.ReplaceAll(result, key, "")
		}
	}
	return result
}

func extractFeishuMessageContent(messageType, content string) (string, []string, []FeishuFileAttachment) {
	obj, ok := decodeJSONObject([]byte(content))
	if !ok {
		return "", nil, nil
	}

	switch messageType {
	case "text":
		return stringAt(obj, "text"), nil, nil

	case "image":
		if key := stringAt(obj, "image_key"); key != "" {
			return "", []string{key}, nil
		}
		return "", nil, nil

	case "file":
		if key := stringAt(obj, "file_key"); key != "" {
			name := strings.TrimSpace(stringAt(obj, "file_name"))
			if name == "" {
				name = key
			}
			return "", nil, []FeishuFileAttachment{{FileKey: key, FileName: name, Kind: AttachmentKindFile}}
		}
		return "", nil, nil

	case "media":
		if key := stringAt(obj, "file_key"); key != "" {
			name := strings.TrimSpace(stringAt(obj, "file_name"))
			if name == "" {
				name = key + ".mp4"
			}
			return "", nil, []FeishuFileAttachment{{FileKey: key, FileName: name, Kind: AttachmentKindVideo}}
		}
		return "", nil, nil

	case "audio":
		if key := stringAt(obj, "file_key"); key != "" {
			name := strings.TrimSpace(stringAt(obj, "file_name"))
			if name == "" {
				name = key + ".opus"
			}
			return "", nil, []FeishuFileAttachment{{FileKey: key, FileName: name, Kind: AttachmentKindAudio}}
		}
		return "", nil, nil

	case "post":
		return extractFeishuPostContent(obj)

	case "interactive":
		text, images := extractFeishuInteractiveContent(obj)
		return text, images, nil

	default:
		return "", nil, nil
	}
}

func extractFeishuInteractiveContent(obj map[string]any) (string, []string) {
	var lines []string
	var imageKeys []string

	if title := strings.TrimSpace(stringAt(obj, "title")); title != "" {
		lines = append(lines, title)
	} else if header := mapAt(obj, "header"); header != nil {
		if titleObj := mapAt(header, "title"); titleObj != nil {
			content := strings.TrimSpace(firstNonEmpty(stringAt(titleObj, "content"), stringAt(titleObj, "text")))
			if content != "" {
				lines = append(lines, content)
			}
		} else if titleText := strings.TrimSpace(stringAt(header, "title")); titleText != "" {
			lines = append(lines, titleText)
		}
	}

	if rows, ok := as2DMaps(obj["elements"]); ok {
		appendFeishuRichParagraphs(rows, &lines, &imageKeys)
	} else if flat := sliceOfMapsAt(obj, "elements"); len(flat) > 0 {
		appendFeishuCardElements(flat, &lines, &imageKeys)
	}

	if body := mapAt(obj, "body"); body != nil {
		if bodyElems := sliceOfMapsAt(body, "elements"); len(bodyElems) > 0 {
			appendFeishuCardElements(bodyElems, &lines, &imageKeys)
		}
	}

	return strings.Join(lines, "\n"), imageKeys
}

func appendFeishuRichParagraphs(paragraphs [][]map[string]any, lines *[]string, imageKeys *[]string) {
	for _, para := range paragraphs {
		var parts []string
		for _, elem := range para {
			tag := stringAt(elem, "tag")
			switch tag {
			case "text", "lark_md", "markdown":
				if text := firstNonEmpty(stringAt(elem, "text"), stringAt(elem, "content")); text != "" {
					parts = append(parts, text)
				}
			case "a":
				text := stringAt(elem, "text")
				href := stringAt(elem, "href")
				if href != "" && href != text {
					if text == "" {
						parts = append(parts, href)
					} else {
						parts = append(parts, "["+text+"]("+href+")")
					}
				} else if text != "" {
					parts = append(parts, text)
				}
			case "at":
				if name := stringAt(elem, "user_name"); name != "" {
					parts = append(parts, "@"+name)
				}
			case "img":
				if key := firstNonEmpty(stringAt(elem, "image_key"), stringAt(elem, "img_key")); key != "" {
					*imageKeys = append(*imageKeys, key)
				}
			case "button":
				if text := stringAt(elem, "text"); text != "" {
					parts = append(parts, "["+text+"]")
				}
			default:
				if text := firstNonEmpty(stringAt(elem, "text"), stringAt(elem, "content")); text != "" {
					parts = append(parts, text)
				}
			}
		}
		if joined := strings.TrimSpace(strings.Join(parts, "")); joined != "" {
			*lines = append(*lines, joined)
		}
	}
}

func appendFeishuCardElements(elements []map[string]any, lines *[]string, imageKeys *[]string) {
	for _, elem := range elements {
		tag := stringAt(elem, "tag")
		switch tag {
		case "markdown", "lark_md", "plain_text":
			if text := strings.TrimSpace(firstNonEmpty(stringAt(elem, "content"), stringAt(elem, "text"))); text != "" {
				*lines = append(*lines, text)
			}
		case "div":
			if textObj := mapAt(elem, "text"); textObj != nil {
				if text := strings.TrimSpace(firstNonEmpty(stringAt(textObj, "content"), stringAt(textObj, "text"))); text != "" {
					*lines = append(*lines, text)
				}
			}
			for _, field := range sliceOfMapsAt(elem, "fields") {
				if textObj := mapAt(field, "text"); textObj != nil {
					if text := strings.TrimSpace(firstNonEmpty(stringAt(textObj, "content"), stringAt(textObj, "text"))); text != "" {
						*lines = append(*lines, text)
					}
				}
			}
		case "img":
			if key := firstNonEmpty(stringAt(elem, "img_key"), stringAt(elem, "image_key")); key != "" {
				*imageKeys = append(*imageKeys, key)
			}
		case "note", "column_set", "column", "collapsible_panel":
			if nested := sliceOfMapsAt(elem, "elements"); len(nested) > 0 {
				appendFeishuCardElements(nested, lines, imageKeys)
			}
			if cols := sliceOfMapsAt(elem, "columns"); len(cols) > 0 {
				appendFeishuCardElements(cols, lines, imageKeys)
			}
		default:
			if nested := sliceOfMapsAt(elem, "elements"); len(nested) > 0 {
				appendFeishuCardElements(nested, lines, imageKeys)
			}
		}
	}
}

func extractFeishuPostContent(obj map[string]any) (string, []string, []FeishuFileAttachment) {
	var localeBody map[string]any
	usedOuter := false
	switch {
	case obj["content"] != nil:
		localeBody = obj
		usedOuter = true
	case mapAt(obj, "zh_cn") != nil:
		localeBody = mapAt(obj, "zh_cn")
	case mapAt(obj, "en_us") != nil:
		localeBody = mapAt(obj, "en_us")
	default:
		keys := make([]string, 0, len(obj))
		for k := range obj {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			if sub := mapAt(obj, k); sub != nil {
				localeBody = sub
				break
			}
		}
		if localeBody == nil && obj["files"] != nil {
			localeBody = obj
			usedOuter = true
		}
	}
	if localeBody == nil {
		return "", nil, nil
	}

	var lines []string
	var imageKeys []string
	var files []FeishuFileAttachment

	if title := stringAt(localeBody, "title"); strings.TrimSpace(title) != "" {
		lines = append(lines, title)
	}
	if paragraphs, ok := as2DMaps(localeBody["content"]); ok {
		for _, para := range paragraphs {
			var parts []string
			for _, elem := range para {
				tag := stringAt(elem, "tag")
				switch tag {
				case "text":
					if text := stringAt(elem, "text"); text != "" {
						parts = append(parts, text)
					}
				case "a":
					text := stringAt(elem, "text")
					href := stringAt(elem, "href")
					if href != "" && href != text {
						if text == "" {
							parts = append(parts, href)
						} else {
							parts = append(parts, "["+text+"]("+href+")")
						}
					} else if text != "" {
						parts = append(parts, text)
					}
				case "at":
					if name := stringAt(elem, "user_name"); name != "" {
						parts = append(parts, "@"+name)
					}
				case "img":
					if key := stringAt(elem, "image_key"); key != "" {
						imageKeys = append(imageKeys, key)
					}
				case "media":
					if key := stringAt(elem, "file_key"); key != "" {
						name := strings.TrimSpace(stringAt(elem, "file_name"))
						if name == "" {
							name = key + ".mp4"
						}
						files = append(files, FeishuFileAttachment{FileKey: key, FileName: name, Kind: AttachmentKindVideo})
					}
				case "file":
					if key := stringAt(elem, "file_key"); key != "" {
						name := strings.TrimSpace(stringAt(elem, "file_name"))
						if name == "" {
							name = key
						}
						files = append(files, FeishuFileAttachment{FileKey: key, FileName: name, Kind: AttachmentKindFile})
					}
				}
			}
			if joined := strings.Join(parts, ""); joined != "" {
				lines = append(lines, joined)
			}
		}
	}

	// 解析顶层 files 数组（飞书客户端发送「文本 + 文件」post 时附件位于此字段）。
	topLevelFiles := sliceOfMapsAt(localeBody, "files")
	if len(topLevelFiles) == 0 && !usedOuter {
		topLevelFiles = sliceOfMapsAt(obj, "files")
	}
	if len(topLevelFiles) > 0 {
		seen := make(map[string]struct{}, len(files))
		for _, f := range files {
			seen[f.FileKey] = struct{}{}
		}
		for _, item := range topLevelFiles {
			if isFolder, _ := item["is_folder"].(bool); isFolder {
				continue
			}
			key := stringAt(item, "file_key")
			if key == "" {
				continue
			}
			if _, dup := seen[key]; dup {
				continue
			}
			seen[key] = struct{}{}
			name := strings.TrimSpace(stringAt(item, "file_name"))
			if name == "" {
				name = key
			}
			files = append(files, FeishuFileAttachment{FileKey: key, FileName: name, Kind: AttachmentKindFile})
		}
	}

	return strings.Join(lines, "\n"), imageKeys, files
}

func decodeJSONObject(data []byte) (map[string]any, bool) {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var obj map[string]any
	if err := dec.Decode(&obj); err != nil || obj == nil {
		return nil, false
	}
	return obj, true
}

func mapAt(m map[string]any, key string) map[string]any {
	if m == nil {
		return nil
	}
	sub, _ := m[key].(map[string]any)
	return sub
}

func stringAt(m map[string]any, key string) string {
	if m == nil {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func sliceOfMapsAt(m map[string]any, key string) []map[string]any {
	if m == nil {
		return nil
	}
	raw, ok := m[key].([]any)
	if !ok {
		return nil
	}
	out := make([]map[string]any, 0, len(raw))
	for _, item := range raw {
		if obj, ok := item.(map[string]any); ok {
			out = append(out, obj)
		}
	}
	return out
}

func as2DMaps(v any) ([][]map[string]any, bool) {
	outer, ok := v.([]any)
	if !ok || len(outer) == 0 {
		return nil, false
	}
	rows := make([][]map[string]any, 0, len(outer))
	for _, rowRaw := range outer {
		inner, ok := rowRaw.([]any)
		if !ok {
			return nil, false
		}
		row := make([]map[string]any, 0, len(inner))
		for _, elemRaw := range inner {
			if elem, ok := elemRaw.(map[string]any); ok {
				row = append(row, elem)
			}
		}
		rows = append(rows, row)
	}
	return rows, true
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}
