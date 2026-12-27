package schedule

import (
	"database/sql"
	"path/filepath"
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

func execScheduleTestSQL(t testing.TB, root, query string) {
	t.Helper()
	db, err := sql.Open("sqlite", "file:"+filepath.Join(root, "state", store.SQLiteDBFileName)+"?mode=rw&_pragma=busy_timeout(5000)")
	if err != nil {
		t.Fatalf("打开原始数据库失败: %v", err)
	}
	defer db.Close()
	if _, err := db.Exec(query); err != nil {
		t.Fatalf("执行原始 SQL 失败: %v", err)
	}
}
