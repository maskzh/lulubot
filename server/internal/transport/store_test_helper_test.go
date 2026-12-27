package transport

import (
	"testing"

	"github.com/maskzh/lulubot/server/internal/store"
)

func mustOpenTestStore(t testing.TB, root string) *store.SQLStore {
	t.Helper()
	st, err := store.Open(root)
	if err != nil {
		t.Fatalf("打开测试存储失败: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}
