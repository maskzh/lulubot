package main

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func startCLISettingsTestServer(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	t.Setenv(store.HomeEnvName, root)
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	eng := engine.New(st, engine.Options{
		Build:                "settings-cli-test",
		HomeDirectory:        root,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath: filepath.Join(st.RunDir(), socketFileName),
		Build:      "settings-cli-test",
		Handler:    eng,
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	t.Cleanup(srv.Close)
	return root
}

func runSettingsCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var out, errBuf bytes.Buffer
	code := runWithIO(args, strings.NewReader(""), &out, &errBuf)
	return code, out.String(), errBuf.String()
}

func TestCLISettings(t *testing.T) {
	startCLISettingsTestServer(t)

	// 1. 默认展示
	code, out, errOut := runSettingsCLI(t, "settings")
	if code != exitCodeOK {
		t.Fatalf("settings 失败 code=%d stderr=%s", code, errOut)
	}
	for _, want := range []string{"远程访问：关闭", "语音转文字提供商：deepseek", "DEEPSEEK_API_KEY", "未配置", "（默认）"} {
		if !strings.Contains(out, want) {
			t.Fatalf("settings 输出缺少 %q: %q", want, out)
		}
	}

	// 2. 逐项修改并整份提交
	steps := [][]string{
		{"settings", "set", "speechToTextProvider", "magpie"},
		{"settings", "set", "magpieEnabled", "true"},
		{"settings", "set", "magpieBaseURL", "http://127.0.0.1:3425"},
		{"settings", "set", "barkPushEnabled", "true"},
		{"settings", "set", "enableRemoteAccess", "true"},
		{"settings", "set", "deepseekEnabled", "false"},
	}
	for _, args := range steps {
		if code, _, errOut := runSettingsCLI(t, args...); code != exitCodeOK {
			t.Fatalf("%v 失败 code=%d stderr=%s", args, code, errOut)
		}
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	got := snap.ServerSettings
	if got.SpeechToTextProvider != protocol.SpeechProviderMagpie || !got.MagpieEnabled || got.MagpieBaseURL != "http://127.0.0.1:3425" ||
		!got.BarkPushEnabled || !got.EnableRemoteAccess || got.DeepSeekEnabled || got.DeepSeekBaseURL != "" {
		t.Fatalf("服务端设置未按要求更新: %+v", got)
	}

	// 3. 非法设置项与非法值应报错
	for _, args := range [][]string{
		{"settings", "set", "unknownKey", "true"},
		{"settings", "set", "speechToTextProvider", "other"},
		{"settings", "set", "barkPushEnabled", "maybe"},
		{"settings", "set", "barkPushEnabled"},
	} {
		if code, _, _ := runSettingsCLI(t, args...); code == exitCodeOK {
			t.Fatalf("%v 应失败", args)
		}
	}

	// 4. 密钥写入、查看与清除（状态不含明文）
	if code, _, errOut := runSettingsCLI(t, "settings", "secret", "set", secrets.BarkPushURL, "https://api.day.app/token"); code != exitCodeOK {
		t.Fatalf("secret set 失败 code=%d stderr=%s", code, errOut)
	}
	code, out, errOut = runSettingsCLI(t, "settings", "secret", "list")
	if code != exitCodeOK {
		t.Fatalf("secret list 失败 code=%d stderr=%s", code, errOut)
	}
	if !strings.Contains(out, "BARK_PUSH_URL") || !strings.Contains(out, "已配置") || strings.Contains(out, "api.day.app") {
		t.Fatalf("secret list 输出不符: %q", out)
	}
	if code, _, errOut := runSettingsCLI(t, "settings", "secret", "clear", secrets.BarkPushURL); code != exitCodeOK {
		t.Fatalf("secret clear 失败 code=%d stderr=%s", code, errOut)
	}
	status, err := fetchSecretStatus(secrets.BarkPushURL)
	if err != nil {
		t.Fatalf("fetchSecretStatus 失败: %v", err)
	}
	if status.IsConfigured {
		t.Fatalf("密钥应已清除: %+v", status)
	}
	if code, _, _ := runSettingsCLI(t, "settings", "secret", "set", "NOT_A_SECRET", "x"); code == exitCodeOK {
		t.Fatal("未知密钥名应失败")
	}
}
