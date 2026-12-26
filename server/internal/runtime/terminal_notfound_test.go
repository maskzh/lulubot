package runtime

import (
	"context"
	"errors"
	"testing"
)

func TestQueryTerminalStatusCheckedNotFound(t *testing.T) {
	cases := []struct {
		name      string
		err       error
		wantOffln bool
	}{
		{"退出码 3", &ExecutionError{Kind: ErrKindCommandFailed, ExitCode: 3, Detail: `{"error":{"kind":"not_found"}}`}, true},
		{"kind=not_found", &ExecutionError{Kind: ErrKindCommandFailed, ExitCode: 1, Detail: `{"error":{"kind":"not_found","message":"missing"}}`}, true},
		{"普通错误", &ExecutionError{Kind: ErrKindCommandFailed, ExitCode: 1, Detail: "boom"}, false},
		{"非执行错误", errors.New("pipe closed"), false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			runner := &fakeRunner{handler: func(_ context.Context, spec CommandSpec) (string, error) {
				if len(spec.Args) > 0 && spec.Args[0] == "get" {
					return "", tc.err
				}
				return "", nil
			}}
			rt := NewHerdrRuntime(HerdrOptions{Runner: runner, BundledHCPath: makeFakeHC(t, dir), SessionName: "nf-test", Timings: fastTimings()})
			st, err := rt.QueryTerminalStatusChecked(context.Background(), "missing")
			if tc.wantOffln {
				if err != nil || st.State != "offline" {
					t.Fatalf("not_found 应返回 offline, got state=%s err=%v", st.State, err)
				}
				return
			}
			if err == nil {
				t.Fatalf("普通查询错误必须返回错误")
			}
		})
	}
}
