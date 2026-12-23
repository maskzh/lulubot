package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"strconv"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// settings 子命令相关常量。
const (
	// settingsCmdUsage settings 子命令帮助说明。
	settingsCmdUsage = `用法：
  lulubot settings [show]                                           查看服务端设置与密钥配置状态
  lulubot settings set <设置项> <值>                                修改服务端设置项
  lulubot settings secret list                                     查看密钥配置状态
  lulubot settings secret set <密钥名> <值>                         写入密钥
  lulubot settings secret clear <密钥名>                           清除密钥
  lulubot settings test-bark [--url <推送地址>] [--encryption-key <密钥>] 发送 Bark 测试推送

设置项：
  enableRemoteAccess        远程访问开关（true / false）
  barkPushEnabled           Bark 推送开关（true / false）
  speechToTextProvider      语音转文字提供商（deepseek / magpie）
  deepseekEnabled           DeepSeek 扩展开关（true / false）
  deepseekBaseURL           DeepSeek API Base URL 覆盖（留空使用默认地址）
  magpieEnabled             Magpie 扩展开关（true / false）
  magpieBaseURL             Magpie 网关根地址覆盖（留空使用默认地址）

密钥名：DEEPSEEK_API_KEY、MAGPIE_API_KEY、BARK_PUSH_URL、BARK_ENCRYPTION_KEY
`
	// settingsDefaultBaseURL 设置项 Base URL 留空时的展示文案。
	settingsDefaultBaseURL = "（默认）"
	// settingsSecretNameWidth 密钥状态列表中密钥名的对齐宽度。
	settingsSecretNameWidth = 22
)

// settingsSecretNames 密钥状态展示与写入校验使用的固定顺序清单。
var settingsSecretNames = []string{
	secrets.DeepSeekAPIKey,
	secrets.MagpieAPIKey,
	secrets.BarkPushURL,
	secrets.BarkEncryptionKey,
}

// settingsUpdateParams updateServerSettings 请求参数（整份设置替换）。
type settingsUpdateParams struct {
	Settings protocol.ServerSettings `json:"settings"`
}

func runSettings(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		return runSettingsShow(stdout, stderr)
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "help", "-h", "--help":
		_, _ = io.WriteString(stdout, settingsCmdUsage)
		return exitCodeOK
	case "show":
		return runSettingsShow(stdout, stderr)
	case "set":
		return runSettingsSet(rest, stdout, stderr)
	case "secret":
		return runSettingsSecret(rest, stdout, stderr)
	case "test-bark":
		return runSettingsTestBark(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 settings 子命令：%s\n%s", sub, settingsCmdUsage)
		return exitCodeErr
	}
}

func runSettingsShow(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	s := normalizeServerSettings(snap.ServerSettings)
	_, _ = fmt.Fprintf(stdout, "远程访问：%s\n", formatBoolLabel(s.EnableRemoteAccess, "开启", "关闭"))
	_, _ = fmt.Fprintf(stdout, "Bark 推送：%s\n", formatBoolLabel(s.BarkPushEnabled, "启用", "关闭"))
	_, _ = fmt.Fprintf(stdout, "语音转文字提供商：%s\n", s.SpeechToTextProvider)
	_, _ = fmt.Fprintf(stdout, "DeepSeek 扩展：%s  Base URL：%s\n",
		formatBoolLabel(s.DeepSeekEnabled, "启用", "关闭"), formatBaseURL(s.DeepSeekBaseURL))
	_, _ = fmt.Fprintf(stdout, "Magpie 扩展：%s  Base URL：%s\n",
		formatBoolLabel(s.MagpieEnabled, "启用", "关闭"), formatBaseURL(s.MagpieBaseURL))

	_, _ = io.WriteString(stdout, "\n密钥：\n")
	for _, name := range settingsSecretNames {
		status, err := fetchSecretStatus(name)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "  %-*s %s\n", settingsSecretNameWidth, name, formatSecretStatus(status))
	}
	return exitCodeOK
}

func runSettingsSet(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, settingsCmdUsage)
		return exitCodeErr
	}
	key := strings.TrimSpace(args[0])
	value := strings.TrimSpace(args[1])

	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	settings := normalizeServerSettings(snap.ServerSettings)
	if err := applyServerSetting(&settings, key, value); err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if err := updateServerSettings(settings); err != nil {
		_, _ = fmt.Fprintf(stderr, "更新设置失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已更新设置：%s = %s\n", key, displaySettingValue(settings, key, value))
	return exitCodeOK
}

func runSettingsSecret(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, settingsCmdUsage)
		return exitCodeOK
	}
	switch args[0] {
	case "list":
		for _, name := range settingsSecretNames {
			status, err := fetchSecretStatus(name)
			if err != nil {
				_, _ = fmt.Fprintf(stderr, "%v\n", err)
				return exitCodeErr
			}
			_, _ = fmt.Fprintf(stdout, "%-*s %s\n", settingsSecretNameWidth, name, formatSecretStatus(status))
		}
		return exitCodeOK
	case "set":
		if len(args) != 3 {
			_, _ = io.WriteString(stderr, settingsCmdUsage)
			return exitCodeErr
		}
		name := strings.ToUpper(strings.TrimSpace(args[1]))
		value := strings.TrimSpace(args[2])
		if !secrets.IsAllowed(name) {
			_, _ = fmt.Fprintf(stderr, "不支持的密钥名：%s（可选：%s）\n", args[1], strings.Join(settingsSecretNames, "、"))
			return exitCodeErr
		}
		if value == "" {
			_, _ = fmt.Fprintln(stderr, "密钥值不能为空，清除请使用 secret clear")
			return exitCodeErr
		}
		status, err := setSecret(name, &value)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "写入密钥失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已写入密钥 %s（%s）\n", name, formatSecretStatus(status))
		return exitCodeOK
	case "clear":
		if len(args) != 2 {
			_, _ = io.WriteString(stderr, settingsCmdUsage)
			return exitCodeErr
		}
		name := strings.ToUpper(strings.TrimSpace(args[1]))
		if !secrets.IsAllowed(name) {
			_, _ = fmt.Fprintf(stderr, "不支持的密钥名：%s（可选：%s）\n", args[1], strings.Join(settingsSecretNames, "、"))
			return exitCodeErr
		}
		if _, err := setSecret(name, nil); err != nil {
			_, _ = fmt.Fprintf(stderr, "清除密钥失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已清除密钥 %s\n", name)
		return exitCodeOK
	default:
		_, _ = fmt.Fprintf(stderr, "未知 settings secret 子命令：%s\n%s", args[0], settingsCmdUsage)
		return exitCodeErr
	}
}

func runSettingsTestBark(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("settings test-bark", flag.ContinueOnError)
	fs.SetOutput(stderr)
	pushURL := fs.String("url", "", "临时覆盖推送地址（留空使用已保存的 BARK_PUSH_URL）")
	encryptionKey := fs.String("encryption-key", "", "临时覆盖加密密钥（留空使用已保存的 BARK_ENCRYPTION_KEY）")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	params := struct {
		URL           *string `json:"url,omitempty"`
		EncryptionKey *string `json:"encryptionKey,omitempty"`
	}{}
	if v := strings.TrimSpace(*pushURL); v != "" {
		params.URL = &v
	}
	if v := strings.TrimSpace(*encryptionKey); v != "" {
		params.EncryptionKey = &v
	}
	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodTestBarkPush, params)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if reply.Error != nil {
		_, _ = fmt.Fprintf(stderr, "测试推送失败：%s\n", reply.Error.Message)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "测试推送已发送")
	return exitCodeOK
}

func normalizeServerSettings(s protocol.ServerSettings) protocol.ServerSettings {
	if strings.TrimSpace(s.SpeechToTextProvider) == "" {
		s.SpeechToTextProvider = protocol.SpeechProviderDeepSeek
	}
	return s
}

func applyServerSetting(s *protocol.ServerSettings, key, value string) error {
	switch key {
	case "enableRemoteAccess":
		return setBoolSetting(&s.EnableRemoteAccess, key, value)
	case "barkPushEnabled":
		return setBoolSetting(&s.BarkPushEnabled, key, value)
	case "deepseekEnabled":
		return setBoolSetting(&s.DeepSeekEnabled, key, value)
	case "magpieEnabled":
		return setBoolSetting(&s.MagpieEnabled, key, value)
	case "speechToTextProvider":
		if value != protocol.SpeechProviderDeepSeek && value != protocol.SpeechProviderMagpie {
			return fmt.Errorf("speechToTextProvider 仅支持 %s 或 %s", protocol.SpeechProviderDeepSeek, protocol.SpeechProviderMagpie)
		}
		s.SpeechToTextProvider = value
		return nil
	case "deepseekBaseURL":
		s.DeepSeekBaseURL = value
		return nil
	case "magpieBaseURL":
		s.MagpieBaseURL = value
		return nil
	default:
		return fmt.Errorf("未知设置项：%s\n%s", key, settingsCmdUsage)
	}
}

func setBoolSetting(target *bool, key, value string) error {
	parsed, err := strconv.ParseBool(value)
	if err != nil {
		return fmt.Errorf("设置项 %s 需要布尔值 true 或 false，收到：%s", key, value)
	}
	*target = parsed
	return nil
}

func displaySettingValue(s protocol.ServerSettings, key, raw string) string {
	if key == "deepseekBaseURL" && s.DeepSeekBaseURL == "" {
		return settingsDefaultBaseURL
	}
	if key == "magpieBaseURL" && s.MagpieBaseURL == "" {
		return settingsDefaultBaseURL
	}
	return raw
}

func updateServerSettings(settings protocol.ServerSettings) error {
	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodUpdateServerSettings, settingsUpdateParams{Settings: settings})
	if err != nil {
		return err
	}
	if reply.Error != nil {
		return errors.New(reply.Error.Message)
	}
	return nil
}

func fetchSecretStatus(name string) (protocol.SecretStatus, error) {
	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodSecretStatus, map[string]string{"name": name})
	if err != nil {
		return protocol.SecretStatus{}, err
	}
	if reply.Error != nil {
		return protocol.SecretStatus{}, fmt.Errorf("查询密钥状态失败：%s", reply.Error.Message)
	}
	if reply.Kind != protocol.ReplyKindSecretStatus || reply.SecretStatus == nil {
		return protocol.SecretStatus{}, fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return *reply.SecretStatus, nil
}

func setSecret(name string, value *string) (protocol.SecretStatus, error) {
	params := struct {
		Name  string  `json:"name"`
		Value *string `json:"value,omitempty"`
	}{Name: name, Value: value}
	reply, err := callUnixRPC("", cliConnectTimeout, protocol.MethodSetSecret, params)
	if err != nil {
		return protocol.SecretStatus{}, err
	}
	if reply.Error != nil {
		return protocol.SecretStatus{}, errors.New(reply.Error.Message)
	}
	if reply.Kind != protocol.ReplyKindSecretStatus || reply.SecretStatus == nil {
		return protocol.SecretStatus{}, fmt.Errorf("lulubot server 返回了非预期的应答类型")
	}
	return *reply.SecretStatus, nil
}

func formatBoolLabel(v bool, trueLabel, falseLabel string) string {
	if v {
		return trueLabel
	}
	return falseLabel
}

func formatBaseURL(raw string) string {
	if strings.TrimSpace(raw) == "" {
		return settingsDefaultBaseURL
	}
	return raw
}

func formatSecretStatus(status protocol.SecretStatus) string {
	if !status.IsConfigured {
		return "未配置"
	}
	source := ""
	if status.Source != nil {
		source = *status.Source
	}
	switch source {
	case secrets.SourceEnv:
		return "已配置（环境变量）"
	case secrets.SourceKeychain:
		return "已配置（服务端存储）"
	case "":
		return "已配置"
	default:
		return "已配置（" + source + "）"
	}
}
