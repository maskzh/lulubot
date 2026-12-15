package im

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestFeishuProtobuf_RoundTripAndErrors(t *testing.T) {
	orig := FeishuFrame{
		SeqID:   42,
		LogID:   10086,
		Service: 335544,
		Method:  FeishuMethodData,
		Headers: []FeishuFrameHeader{
			{Key: FeishuHeaderType, Value: FeishuTypeEvent},
			{Key: FeishuHeaderMessageID, Value: "msg-1"},
			{Key: FeishuHeaderSum, Value: "2"},
			{Key: FeishuHeaderSeq, Value: "0"},
		},
		PayloadEncoding: "utf8",
		PayloadType:     "json",
		Payload:         []byte(`{"hello":"world"}`),
		LogIDNew:        "log-new-999",
	}

	encoded := orig.Encode()
	decoded, err := DecodeFeishuFrame(encoded)
	if err != nil {
		t.Fatalf("解码合法帧失败：%v", err)
	}
	if !reflect.DeepEqual(decoded, orig) {
		t.Fatalf("编解码不一致：\ngot:  %+v\nwant: %+v", decoded, orig)
	}
	if v, ok := decoded.HeaderValue(FeishuHeaderType); !ok || v != FeishuTypeEvent {
		t.Fatalf("HeaderValue 读取失败：(%q, %v)", v, ok)
	}

	// 验证未知字段（varint/fixed64/length-delimited/fixed32）可安全跳过。
	withUnknown := append([]byte(nil), encoded...)
	withUnknown = appendVarintField(withUnknown, 15, 7) // unknown varint
	withUnknown = appendTag(withUnknown, 16, protoWireFixed64)
	withUnknown = append(withUnknown, 1, 2, 3, 4, 5, 6, 7, 8)
	withUnknown = appendBytesField(withUnknown, 17, []byte("skip-me"))
	withUnknown = appendTag(withUnknown, 18, protoWireFixed32)
	withUnknown = append(withUnknown, 1, 2, 3, 4)

	decodedUnknown, err := DecodeFeishuFrame(withUnknown)
	if err != nil {
		t.Fatalf("包含未知字段时应可正常解码：%v", err)
	}
	if !reflect.DeepEqual(decodedUnknown, orig) {
		t.Fatalf("跳过未知字段后结果不一致：\ngot:  %+v\nwant: %+v", decodedUnknown, orig)
	}

	// 截断数据 -> ErrProtoTruncated。
	if _, err := DecodeFeishuFrame(encoded[:len(encoded)-3]); !errors.Is(err, ErrProtoTruncated) {
		t.Fatalf("截断数据应返回 ErrProtoTruncated，实际=%v", err)
	}

	// 超长 Varint -> ErrProtoMalformedVarint。
	badVarint := []byte{0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01}
	if _, err := DecodeFeishuFrame(badVarint); !errors.Is(err, ErrProtoMalformedVarint) {
		t.Fatalf("非法 Varint 应返回 ErrProtoMalformedVarint，实际=%v", err)
	}

	// 不支持的 wire type (3) -> ErrProtoUnsupportedWireType。
	if _, err := DecodeFeishuFrame([]byte{(10 << 3) | 3}); !errors.Is(err, ErrProtoUnsupportedWireType) {
		t.Fatalf("非法 wire type 应返回 ErrProtoUnsupportedWireType，实际=%v", err)
	}
}

func TestFeishuEventParser_MessagesAndPolicies(t *testing.T) {
	policy := protocol.DefaultIMChannelPolicy()

	// 1. 单聊文本消息。
	dmText := []byte(`{
		"header":{"event_id":"ev1","event_type":"im.message.receive_v1"},
		"event":{
			"sender":{"sender_type":"user","sender_id":{"open_id":"ou_user1"}},
			"message":{
				"message_id":"om_1",
				"chat_id":"oc_1",
				"chat_type":"p2p",
				"message_type":"text",
				"content":"{\"text\":\"你好，Lulu\"}"
			}
		}
	}`)
	parsed, ok := ParseFeishuMessageEvent(dmText, "ou_bot", policy)
	if !ok {
		t.Fatal("单聊文本消息应解析成功")
	}
	if parsed.ChatType != ChatTypeDirect || parsed.Text != "你好，Lulu" || parsed.SenderID != "ou_user1" {
		t.Fatalf("单聊解析结果异常：%+v", parsed)
	}

	// 2. 机器人自发消息必须忽略。
	appSelf := strings.ReplaceAll(string(dmText), `"sender_type":"user"`, `"sender_type":"app"`)
	if _, ok := ParseFeishuMessageEvent([]byte(appSelf), "ou_bot", policy); ok {
		t.Fatal("应用自发消息应被忽略")
	}

	// 3. 群聊 @Bot：未 @ 时忽略，@ 时去除占位符；仅单聊策略下忽略群聊。
	groupEvent := []byte(`{
		"header":{"event_id":"ev2","event_type":"im.message.receive_v1"},
		"event":{
			"sender":{"sender_type":"user","sender_id":{"open_id":"ou_u2"}},
			"message":{
				"message_id":"om_2",
				"chat_id":"oc_group1",
				"chat_type":"group",
				"message_type":"text",
				"mentions":[{"key":"@_user_1","id":{"open_id":"ou_bot"}}],
				"content":"{\"text\":\"@_user_1 帮我看看日志\"}"
			}
		}
	}`)
	if _, ok := ParseFeishuMessageEvent(groupEvent, "ou_other_bot", policy); ok {
		t.Fatal("群聊未 @ 当前机器人时应忽略")
	}
	directOnly := policy
	directOnly.ChatScope = ChatScopeDirectOnly
	if _, ok := ParseFeishuMessageEvent(groupEvent, "ou_bot", directOnly); ok {
		t.Fatal("directOnly 策略应忽略群聊消息")
	}
	gParsed, ok := ParseFeishuMessageEvent(groupEvent, "ou_bot", policy)
	if !ok || gParsed.ChatType != ChatTypeGroup || gParsed.Text != "帮我看看日志" {
		t.Fatalf("群聊 @Bot 解析异常：(%v, %+v)", ok, gParsed)
	}

	// 4. 富文本 post（含语言键、链接、图片与顶层 files + 忽略文件夹）。
	postContent, _ := json.Marshal(map[string]any{
		"zh_cn": map[string]any{
			"title": "日报",
			"content": [][]map[string]any{
				{
					{"tag": "text", "text": "详情见 "},
					{"tag": "a", "text": "文档", "href": "https://example.com/doc"},
					{"tag": "img", "image_key": "img_abc"},
				},
			},
			"files": []map[string]any{
				{"file_key": "file_1", "file_name": "report.pdf"},
				{"file_key": "folder_1", "file_name": "dir", "is_folder": true},
			},
		},
	})
	postEvent, _ := json.Marshal(map[string]any{
		"header": map[string]any{"event_id": "ev3", "event_type": FeishuEventMessageReceive},
		"event": map[string]any{
			"sender": map[string]any{"sender_type": "user", "sender_id": map[string]any{"open_id": "ou_u3"}},
			"message": map[string]any{
				"message_id":   "om_3",
				"chat_id":      "oc_3",
				"chat_type":    "p2p",
				"message_type": "post",
				"content":      string(postContent),
			},
		},
	})
	pParsed, ok := ParseFeishuMessageEvent(postEvent, "ou_bot", policy)
	if !ok {
		t.Fatal("post 消息应解析成功")
	}
	if !strings.Contains(pParsed.Text, "日报") || !strings.Contains(pParsed.Text, "[文档](https://example.com/doc)") {
		t.Fatalf("post 文本提取不完整：%q", pParsed.Text)
	}
	if !reflect.DeepEqual(pParsed.ImageKeys, []string{"img_abc"}) {
		t.Fatalf("post 图片提取不符：%v", pParsed.ImageKeys)
	}
	if len(pParsed.Files) != 1 || pParsed.Files[0].FileKey != "file_1" || pParsed.Files[0].FileName != "report.pdf" {
		t.Fatalf("post 文件提取不符：%v", pParsed.Files)
	}

	// 关闭 receiveImages 后图片被过滤。
	noImgPolicy := policy
	noImgPolicy.ReceiveImages = false
	pNoImg, ok := ParseFeishuMessageEvent(postEvent, "ou_bot", noImgPolicy)
	if !ok || len(pNoImg.ImageKeys) != 0 {
		t.Fatalf("receiveImages=false 应清空 imageKeys，实际=%v", pNoImg.ImageKeys)
	}

	// 5. 卡片回调 card.action.trigger + form_value 路径还原。
	cardEvent := []byte(`{
		"header":{"event_id":"ev_card","event_type":"card.action.trigger"},
		"event":{
			"operator":{"open_id":"ou_op"},
			"context":{"open_message_id":"om_card","open_chat_id":"oc_card"},
			"action":{
				"value":{
					"lulubot_surface_id":"surf_1",
					"lulubot_bot_id":"bot_1",
					"lulubot_action":"deploy",
					"lulubot_mode":"blocking",
					"lulubot_context":{"step":2}
				},
				"form_value":{
					"env":"prod",
					"db/host":"127.0.0.1",
					"db/port":5432,
					"confirm":true
				}
			}
		}
	}`)
	if !IsFeishuCardActionEvent(cardEvent) {
		t.Fatal("应识别为卡片回调事件")
	}
	action, ok := ParseFeishuCardAction(cardEvent, "feishu")
	if !ok {
		t.Fatal("卡片回调应解析成功")
	}
	if action.SurfaceID != "surf_1" || action.BotID != "bot_1" || action.ActionName != "deploy" || action.Mode != protocol.SurfaceModeBlocking {
		t.Fatalf("卡片回调基础字段异常：%+v", action)
	}
	if action.Context["step"].Kind != protocol.A2UIKindInt || action.Context["step"].Int != 2 {
		t.Fatalf("卡片回调 context 未保留整数类型：%+v", action.Context)
	}
	if action.FormData["env"].Str != "prod" {
		t.Fatalf("form_value env 不符：%+v", action.FormData["env"])
	}
	dbObj := action.FormData["db"]
	if dbObj.Kind != protocol.A2UIKindObject || dbObj.Object["host"].Str != "127.0.0.1" || dbObj.Object["port"].Int != 5432 {
		t.Fatalf("form_value 嵌套路径未正确还原：%+v", dbObj)
	}

	// 6. 编码卡片回调 ACK 响应（带 toast 与 updatedSurface）。
	title := "部署确认"
	respData, err := EncodeFeishuCardActionResponse(CardActionResponse{
		ToastType:    "success",
		ToastContent: "已提交",
		UpdatedSurface: &protocol.BotSurface{
			ID:     "surf_1",
			BotID:  "bot_1",
			Mode:   protocol.SurfaceModeBlocking,
			Status: protocol.SurfaceStatusResolved,
			Title:  &title,
			Components: []map[string]protocol.A2UIValue{
				{"id": protocol.A2UIString("root"), "component": protocol.A2UIString("Text"), "text": protocol.A2UIString("完成")},
			},
		},
	})
	if err != nil {
		t.Fatalf("编码卡片回调响应失败：%v", err)
	}
	var decodedResp map[string]any
	if err := json.Unmarshal(respData, &decodedResp); err != nil {
		t.Fatalf("响应 JSON 非法：%v", err)
	}
	if mapAt(decodedResp, "toast")["content"] != "已提交" {
		t.Fatalf("toast 内容不符：%v", decodedResp["toast"])
	}
	if mapAt(decodedResp, "card")["type"] != "raw" {
		t.Fatalf("card.type 应为 raw：%v", decodedResp["card"])
	}
}

func TestFeishuLocalImageResolver_AndMarkdownCardSplitting(t *testing.T) {
	dir := t.TempDir()
	img1 := filepath.Join(dir, "chart.png")
	imgSpace := filepath.Join(dir, "my photo (1).jpg")
	if err := os.WriteFile(img1, []byte("pngdata"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(imgSpace, []byte("jpgdata"), 0o600); err != nil {
		t.Fatal(err)
	}

	md := strings.Join([]string{
		"结果如下：",
		"![图表](" + img1 + ")",
		"重复引用：![图表2](" + img1 + " \"title\")",
		"空格路径：![照片](<" + imgSpace + ">)",
		"行内代码不替换：`![code](" + img1 + ")`",
		"```markdown",
		"![fenced](" + img1 + ")",
		"```",
		"远程链接不动：![web](https://example.com/a.png)",
	}, "\n")

	uploadCount := map[string]int{}
	resolved := ResolveMarkdownImages(context.Background(), md, func(_ context.Context, path string) (string, error) {
		uploadCount[path]++
		if path == img1 {
			return "img_v3_chart", nil
		}
		return "img_v3_photo", nil
	})

	if uploadCount[img1] != 1 {
		t.Fatalf("同一本地图片应去重只上传 1 次，实际=%d", uploadCount[img1])
	}
	if uploadCount[imgSpace] != 1 {
		t.Fatalf("含空格本地图片应上传 1 次，实际=%d", uploadCount[imgSpace])
	}
	if !strings.Contains(resolved, "![图表](img_v3_chart)") || !strings.Contains(resolved, "![图表2](img_v3_chart)") {
		t.Fatalf("本地图片未替换为 img_key：%s", resolved)
	}
	if !strings.Contains(resolved, "![照片](img_v3_photo)") {
		t.Fatalf("含空格尖括号图片未正确替换：%s", resolved)
	}
	if !strings.Contains(resolved, "`![code]("+img1+")`") {
		t.Fatalf("行内代码中的图片语法不应被替换：%s", resolved)
	}
	if !strings.Contains(resolved, "![fenced]("+img1+")") {
		t.Fatalf("围栏代码块中的图片语法不应被替换：%s", resolved)
	}

	// 验证独占行的 ![图表](img_v3_chart) 被拆成 Card 2.0 原生 img 元素，且代码块中的独占行不被拆。
	cardInput := "第一段\n![图表](img_v3_chart)\n```\n![代码块图片](img_v3_in_code)\n```\n尾段"
	cardJSON, err := InteractiveMarkdownCardJSON(cardInput)
	if err != nil {
		t.Fatalf("构造卡片 JSON 失败：%v", err)
	}
	var card map[string]any
	if err := json.Unmarshal([]byte(cardJSON), &card); err != nil {
		t.Fatalf("卡片 JSON 非法：%v", err)
	}
	elems := sliceOfMapsAt(mapAt(card, "body"), "elements")
	if len(elems) != 3 {
		t.Fatalf("期望拆分为 [markdown, img, markdown] 共 3 个元素，实际=%d: %v", len(elems), elems)
	}
	if elems[0]["tag"] != "markdown" || elems[1]["tag"] != "img" || elems[1]["img_key"] != "img_v3_chart" || elems[2]["tag"] != "markdown" {
		t.Fatalf("卡片元素结构不符：%v", elems)
	}
	if elems[1]["scale_type"] != feishuCardImageScaleType || elems[1]["preview"] != true {
		t.Fatalf("img 元素属性不符：%v", elems[1])
	}
	if !strings.Contains(elems[2]["content"].(string), "img_v3_in_code") {
		t.Fatalf("代码块里的 img 不应被拆分：%v", elems[2])
	}

	// 验证分片。
	chunks := SplitMarkdownChunks("第一段\n\n第二段\n\n第三段", 8)
	if len(chunks) != 2 || chunks[0] != "第一段\n\n第二段" || chunks[1] != "第三段" {
		t.Fatalf("段落分片结果异常：%v", chunks)
	}
}

func TestA2UIFeishuTranslator_FullComponentsAndReadOnly(t *testing.T) {
	title := "发布审批"
	replyText := "已生成发布方案，请确认参数。"
	surface := protocol.BotSurface{
		ID:          "surf-deploy",
		BotID:       "bot-ops",
		Mode:        protocol.SurfaceModeBlocking,
		Status:      protocol.SurfaceStatusActive,
		Title:       &title,
		IMReplyText: &replyText,
		Data: map[string]protocol.A2UIValue{
			"env":     protocol.A2UIString("staging"),
			"tags":    protocol.A2UIArray(protocol.A2UIString("a"), protocol.A2UIString("b")),
			"note":    protocol.A2UIString("灰度发布"),
			"confirm": protocol.A2UIBool(true),
			"imgPath": protocol.A2UIString("/tmp/preview.png"),
		},
		Components: []map[string]protocol.A2UIValue{
			{
				"id":        protocol.A2UIString("root"),
				"component": protocol.A2UIString("Column"),
				"children": protocol.A2UIArray(
					protocol.A2UIString("h1"),
					protocol.A2UIString("row"),
					protocol.A2UIString("img"),
					protocol.A2UIString("tf"),
					protocol.A2UIString("cb"),
					protocol.A2UIString("cp"),
					protocol.A2UIString("dt"),
					protocol.A2UIString("tbl"),
					protocol.A2UIString("cht"),
					protocol.A2UIString("btn_ok"),
				),
			},
			{"id": protocol.A2UIString("h1"), "component": protocol.A2UIString("Text"), "text": protocol.A2UIString("概览"), "variant": protocol.A2UIString("h2")},
			{"id": protocol.A2UIString("row"), "component": protocol.A2UIString("Row"), "children": protocol.A2UIArray(protocol.A2UIString("c1"), protocol.A2UIString("c2"))},
			{"id": protocol.A2UIString("c1"), "component": protocol.A2UIString("Text"), "text": protocol.A2UIString("左列")},
			{"id": protocol.A2UIString("c2"), "component": protocol.A2UIString("Text"), "text": protocol.A2UIString("右列"), "variant": protocol.A2UIString("caption")},
			{"id": protocol.A2UIString("img"), "component": protocol.A2UIString("Image"), "url": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/imgPath")}), "alt": protocol.A2UIString("预览")},
			{"id": protocol.A2UIString("tf"), "component": protocol.A2UIString("TextField"), "label": protocol.A2UIString("备注"), "variant": protocol.A2UIString("longText"), "value": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/note")})},
			{"id": protocol.A2UIString("cb"), "component": protocol.A2UIString("CheckBox"), "label": protocol.A2UIString("已知晓风险"), "value": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/confirm")})},
			{
				"id":        protocol.A2UIString("cp"),
				"component": protocol.A2UIString("ChoicePicker"),
				"label":     protocol.A2UIString("目标环境"),
				"variant":   protocol.A2UIString("mutuallyExclusive"),
				"value":     protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/env")}),
				"options": protocol.A2UIArray(
					protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("预发"), "value": protocol.A2UIString("staging")}),
					protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("生产"), "value": protocol.A2UIString("prod")}),
				),
			},
			{"id": protocol.A2UIString("dt"), "component": protocol.A2UIString("DateTimeInput"), "label": protocol.A2UIString("发布时间"), "enableDate": protocol.A2UIBool(true), "enableTime": protocol.A2UIBool(true), "value": protocol.A2UIString("2026-12-15 20:00")},
			{
				"id":        protocol.A2UIString("tbl"),
				"component": protocol.A2UIString("Table"),
				"columns": protocol.A2UIArray(
					protocol.A2UIObject(map[string]protocol.A2UIValue{"key": protocol.A2UIString("svc"), "label": protocol.A2UIString("服务")}),
					protocol.A2UIObject(map[string]protocol.A2UIValue{"key": protocol.A2UIString("qps"), "label": protocol.A2UIString("QPS"), "align": protocol.A2UIString("end")}),
				),
				"rows": protocol.A2UIArray(
					protocol.A2UIObject(map[string]protocol.A2UIValue{"svc": protocol.A2UIString("gateway"), "qps": protocol.A2UIFloat(1200.0)}),
				),
			},
			{
				"id":        protocol.A2UIString("cht"),
				"component": protocol.A2UIString("Chart"),
				"type":      protocol.A2UIString("bar"),
				"title":     protocol.A2UIString("延迟对比"),
				"chartData": protocol.A2UIArray(
					protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("P95"), "value": protocol.A2UIInt(20), "series": protocol.A2UIString("旧版")}),
					protocol.A2UIObject(map[string]protocol.A2UIValue{"label": protocol.A2UIString("P95"), "value": protocol.A2UIInt(12), "series": protocol.A2UIString("新版")}),
				),
			},
			{
				"id":        protocol.A2UIString("btn_ok"),
				"component": protocol.A2UIString("Button"),
				"child":     protocol.A2UIString("btn_ok_txt"),
				"variant":   protocol.A2UIString("primary"),
				"action": protocol.A2UIObject(map[string]protocol.A2UIValue{
					"event": protocol.A2UIObject(map[string]protocol.A2UIValue{
						"name":    protocol.A2UIString("confirm_deploy"),
						"context": protocol.A2UIObject(map[string]protocol.A2UIValue{"env": protocol.A2UIObject(map[string]protocol.A2UIValue{"@path": protocol.A2UIString("/env")})}),
					}),
				}),
			},
			{"id": protocol.A2UIString("btn_ok_txt"), "component": protocol.A2UIString("Text"), "text": protocol.A2UIString("确认发布")},
		},
	}

	// 验证图片 URL 提取支持 @path。
	urls := ExtractSurfaceImageURLs(surface)
	if !reflect.DeepEqual(urls, []string{"/tmp/preview.png"}) {
		t.Fatalf("ExtractSurfaceImageURLs 异常：%v", urls)
	}

	rawJSON, err := TranslateA2UIToJSON(surface, map[string]string{"/tmp/preview.png": "img_uploaded_1"})
	if err != nil {
		t.Fatalf("转译失败：%v", err)
	}
	var card map[string]any
	if err := json.Unmarshal([]byte(rawJSON), &card); err != nil {
		t.Fatalf("输出非合法 JSON：%v", err)
	}
	if card["schema"] != FeishuCardSchemaVersion {
		t.Fatalf("schema 应为 2.0，实际=%v", card["schema"])
	}
	if mapAt(card, "header")["template"] != "blue" {
		t.Fatalf("active 卡片 header.template 应为 blue，实际=%v", mapAt(card, "header")["template"])
	}
	bodyElems := sliceOfMapsAt(mapAt(card, "body"), "elements")
	if len(bodyElems) != 3 || bodyElems[0]["content"] != replyText || bodyElems[1]["tag"] != "hr" || bodyElems[2]["tag"] != "form" {
		t.Fatalf("body 顶层应为 [replyText, hr, form]，实际=%v", bodyElems)
	}

	formElems := sliceOfMapsAt(bodyElems[2], "elements")
	foundTags := map[string]map[string]any{}
	for _, el := range formElems {
		tag, _ := el["tag"].(string)
		foundTags[tag] = el
	}
	for _, wantTag := range []string{"column_set", "img", "input", "checker", "select_static", "picker_datetime", "table", "chart", "button"} {
		if _, ok := foundTags[wantTag]; !ok {
			t.Fatalf("表单内缺少转译元素 tag=%s", wantTag)
		}
	}
	if foundTags["img"]["img_key"] != "img_uploaded_1" {
		t.Fatalf("img 元素应使用已上传 img_key：%v", foundTags["img"])
	}
	if foundTags["button"]["form_action_type"] != "submit" || foundTags["button"]["name"] != "submit_btn_ok" {
		t.Fatalf("主按钮应标记为表单提交按钮：%v", foundTags["button"])
	}
	tableRows := sliceOfMapsAt(foundTags["table"], "rows")
	if len(tableRows) != 1 || tableRows[0]["c1"] != "1200" {
		t.Fatalf("表格数值格式化不符：%v", tableRows)
	}
	chartSpec := mapAt(foundTags["chart"], "chart_spec")
	if chartSpec["seriesField"] != "series" {
		t.Fatalf("多系列柱状图应带 seriesField：%v", chartSpec)
	}

	// 验证已提交（resolved）只读态：无 form、无 button、绿色 header、含已提交摘要。
	resolvedSurface := surface
	resolvedSurface.Status = protocol.SurfaceStatusResolved
	resolvedSurface.LastAction = &protocol.SurfaceActionRecord{Name: "confirm_deploy"}
	roObj := TranslateA2UIToObject(resolvedSurface, nil)
	if mapAt(roObj, "header")["template"] != "green" {
		t.Fatalf("resolved 卡片 header.template 应为 green，实际=%v", mapAt(roObj, "header")["template"])
	}
	roJSON, _ := json.Marshal(roObj)
	roStr := string(roJSON)
	if strings.Contains(roStr, `"tag":"form"`) || strings.Contains(roStr, `"tag":"button"`) {
		t.Fatalf("只读卡片不应包含 form 或 button：%s", roStr)
	}
	if !strings.Contains(roStr, "✅ 已提交（confirm_deploy）") {
		t.Fatalf("只读卡片缺少提交状态页脚：%s", roStr)
	}
}

func TestResolveLocalImagePathDoesNotDoubleUnescape(t *testing.T) {
	got, ok := ResolveLocalImagePath("file:///tmp/a%2520b.png")
	if !ok || got != "/tmp/a%20b.png" {
		t.Fatalf("file:// URL 不应二次解码，期望 /tmp/a%%20b.png，实际=(%q, %v)", got, ok)
	}
}
