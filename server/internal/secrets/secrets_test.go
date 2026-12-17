package secrets

import (
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
)

func TestSecrets_PriorityAndStatus(t *testing.T) {
	store := NewMemoryStore(map[string]string{
		DeepSeekAPIKey: "stored-key",
	})

	// 环境变量优先于持久化存储。
	s := New(store, map[string]string{
		DeepSeekAPIKey: "  env-key \n",
	})
	if val, ok := s.Value(DeepSeekAPIKey); !ok || val != "env-key" {
		t.Fatalf("期望优先读取环境变量 env-key，实际=(%q, %v)", val, ok)
	}
	st := s.Status(DeepSeekAPIKey)
	if !st.IsConfigured || st.Source == nil || *st.Source != SourceEnv {
		t.Fatalf("期望状态为 env 已配置，实际=%+v", st)
	}

	// 环境变量为空白时回退至持久化存储。
	s2 := New(store, map[string]string{
		DeepSeekAPIKey: "   ",
	})
	if val, ok := s2.Value(DeepSeekAPIKey); !ok || val != "stored-key" {
		t.Fatalf("期望回退读取存储 stored-key，实际=(%q, %v)", val, ok)
	}
	st2 := s2.Status(DeepSeekAPIKey)
	if !st2.IsConfigured || st2.Source == nil || *st2.Source != SourceKeychain {
		t.Fatalf("期望状态为 keychain 已配置，实际=%+v", st2)
	}

	// 清除后应报告未配置。
	if err := s2.Set(DeepSeekAPIKey, nil); err != nil {
		t.Fatalf("清除密钥失败：%v", err)
	}
	if val, ok := s2.Value(DeepSeekAPIKey); ok || val != "" {
		t.Fatalf("清除后不应返回密钥，实际=(%q, %v)", val, ok)
	}
	st3 := s2.Status(DeepSeekAPIKey)
	if st3.IsConfigured || st3.Source != nil {
		t.Fatalf("清除后应为未配置，实际=%+v", st3)
	}
}

func TestSecrets_WhitelistAndSetTrim(t *testing.T) {
	store := NewMemoryStore(nil)
	s := New(store, nil)

	// 不在白名单的密钥名应被拒绝。
	val := "abc"
	err := s.Set("UNKNOWN_KEY", &val)
	if !errors.Is(err, ErrUnsupportedName) {
		t.Fatalf("期望 ErrUnsupportedName，实际=%v", err)
	}
	if v, ok := s.Value("UNKNOWN_KEY"); ok || v != "" {
		t.Fatalf("未知密钥名不应返回值，实际=(%q, %v)", v, ok)
	}
	if st := s.Status("UNKNOWN_KEY"); st.IsConfigured || st.Source != nil {
		t.Fatalf("未知密钥名状态应为未配置，实际=%+v", st)
	}

	// Bark 推送地址与加密密钥同样在白名单内。
	for _, name := range []string{BarkPushURL, BarkEncryptionKey} {
		v := "  " + name + "-value  "
		if err := s.Set(name, &v); err != nil {
			t.Fatalf("写入 %s 失败：%v", name, err)
		}
		if got, ok := s.Value(name); !ok || got != name+"-value" {
			t.Fatalf("%s 读回不符，实际=(%q, %v)", name, got, ok)
		}
	}

	// 写入时自动去除首尾空白。
	padded := "  sk-test-123  \n"
	if err := s.Set(DeepSeekAPIKey, &padded); err != nil {
		t.Fatalf("写入密钥失败：%v", err)
	}
	got, ok := s.Value(DeepSeekAPIKey)
	if !ok || got != "sk-test-123" {
		t.Fatalf("期望读回裁剪后的密钥，实际=(%q, %v)", got, ok)
	}

	// 写入纯空白字符串等价于清除。
	blank := " \t\n "
	if err := s.Set(DeepSeekAPIKey, &blank); err != nil {
		t.Fatalf("空白清除失败：%v", err)
	}
	if _, ok := s.Value(DeepSeekAPIKey); ok {
		t.Fatalf("空白写入后应已清除")
	}
}

func TestFileSecretStore_RoundTripAndPermissions(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "secrets.json")
	store := NewFileSecretStore(path)

	// 文件尚未创建时读取返回未命中且无错。
	if v, ok, err := store.StoredValue(DeepSeekAPIKey); err != nil || ok || v != "" {
		t.Fatalf("期望空文件返回未命中，实际=(%q, %v, %v)", v, ok, err)
	}

	key := "sk-file-secret"
	if err := store.StoreValue(DeepSeekAPIKey, &key); err != nil {
		t.Fatalf("写入文件存储失败：%v", err)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("读取文件元信息失败：%v", err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != secretFileMode {
		t.Fatalf("期望密钥文件权限为 0600，实际=%o", info.Mode().Perm())
	}

	got, ok, err := store.StoredValue(DeepSeekAPIKey)
	if err != nil || !ok || got != key {
		t.Fatalf("期望读回 %q，实际=(%q, %v, %v)", key, got, ok, err)
	}

	// 清除条目。
	if err := store.StoreValue(DeepSeekAPIKey, nil); err != nil {
		t.Fatalf("删除文件存储条目失败：%v", err)
	}
	if v, ok, err := store.StoredValue(DeepSeekAPIKey); err != nil || ok || v != "" {
		t.Fatalf("删除后应未命中，实际=(%q, %v, %v)", v, ok, err)
	}
}

func TestKeychainStore_MockCommands(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("仅在 macOS 校验 KeychainStore 命令参数")
	}
	type mockCall struct {
		stdin string
		args  []string
	}
	var calls []mockCall
	store := &KeychainStore{
		service: KeychainService,
		run: func(stdin string, args ...string) ([]byte, []byte, int, error) {
			cp := append([]string(nil), args...)
			calls = append(calls, mockCall{stdin: stdin, args: cp})
			switch args[0] {
			case "find-generic-password":
				if len(calls) == 1 {
					return nil, []byte("The specified item could not be found in the keychain."), securityExitItemNotFound, errors.New("exit status 44")
				}
				return []byte("sk-keychain-val\n"), nil, 0, nil
			case "-i":
				return nil, nil, 0, nil
			case "delete-generic-password":
				return nil, []byte("not found"), securityExitItemNotFound, errors.New("exit status 44")
			default:
				return nil, nil, 1, errors.New("unexpected command")
			}
		},
	}

	// 1. 不存在返回 ("", false, nil)。
	if v, ok, err := store.StoredValue(DeepSeekAPIKey); err != nil || ok || v != "" {
		t.Fatalf("未命中时应返回 false 且无错，实际=(%q, %v, %v)", v, ok, err)
	}
	// 2. 写入参数校验：通过 security -i 标准输入与 -X hex 传值，argv 严禁出现密钥明文。
	secretVal := "sk-super-secret"
	if err := store.StoreValue(DeepSeekAPIKey, &secretVal); err != nil {
		t.Fatalf("写入失败：%v", err)
	}
	wantArgs := []string{"-i"}
	if !reflect.DeepEqual(calls[1].args, wantArgs) {
		t.Fatalf("add 命令参数不匹配：\ngot:  %v\nwant: %v", calls[1].args, wantArgs)
	}
	for _, arg := range calls[1].args {
		if strings.Contains(arg, secretVal) {
			t.Fatalf("命令行参数泄露了密钥明文：%v", calls[1].args)
		}
	}
	wantHex := hex.EncodeToString([]byte(secretVal))
	if !strings.Contains(calls[1].stdin, "add-generic-password") || !strings.Contains(calls[1].stdin, "-X "+wantHex) {
		t.Fatalf("stdin 脚本不符：%q", calls[1].stdin)
	}
	// 3. 命中返回去换行后的值。
	if v, ok, err := store.StoredValue(DeepSeekAPIKey); err != nil || !ok || v != "sk-keychain-val" {
		t.Fatalf("命中返回值不符，实际=(%q, %v, %v)", v, ok, err)
	}
	// 4. 删除不存在项时幂等成功。
	if err := store.StoreValue(DeepSeekAPIKey, nil); err != nil {
		t.Fatalf("删除不存在项应幂等成功，实际=%v", err)
	}

	// 5. 错误信息不能泄露密钥明文。
	failStore := &KeychainStore{
		service: KeychainService,
		run: func(_ string, args ...string) ([]byte, []byte, int, error) {
			return nil, []byte("permission denied"), 36, errors.New("exit status 36")
		},
	}
	err := failStore.StoreValue(DeepSeekAPIKey, &secretVal)
	if err == nil {
		t.Fatal("期望返回错误")
	}
	if strings.Contains(err.Error(), secretVal) {
		t.Fatalf("错误信息泄露了密钥明文：%s", err.Error())
	}
}
