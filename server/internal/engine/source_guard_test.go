package engine

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// guardViolation 源码守卫发现的违规点。
type guardViolation struct {
	File string
	Line int
	Msg  string
}

// bannedStoreWrites 必须经 runLoop 事务提交的 Store 写方法集合。
var bannedStoreWrites = map[string]bool{
	"CommitTasks": true, "UpsertTask": true, "UpsertThread": true, "UpsertSurface": true,
	"DismissActiveBlockingSurfaces": true, "UpsertSchedule": true, "CreateSchedule": true,
	"UpdateSchedule": true, "DeleteSchedule": true, "EnqueueDelivery": true,
	"ClaimDelivery": true, "AckDelivery": true, "SetDeliveryState": true,
}

// bannedTxSyncCalls 事务闭包内禁止调用的主循环同步入口。
var bannedTxSyncCalls = map[string]bool{
	"doSync": true, "doAsync": true, "commitOnLoop": true, "commitLocked": true,
	"commitBootstrap": true, "commitOffLoop": true,
}

func checkSourceViolation(fileName, src string) []guardViolation {
	fset := token.NewFileSet()
	file, err := parser.ParseFile(fset, fileName, src, 0)
	if err != nil {
		return []guardViolation{{File: fileName, Msg: "解析失败：" + err.Error()}}
	}
	var out []guardViolation
	report := func(n ast.Node, msg string) {
		pos := fset.Position(n.Pos())
		out = append(out, guardViolation{File: fileName, Line: pos.Line, Msg: msg})
	}
	// 禁止残留旧锁与旧防撞符号
	ast.Inspect(file, func(n ast.Node) bool {
		if id, ok := n.(*ast.Ident); ok {
			if id.Name == "taskStoreMu" || id.Name == "surfaceStoreMu" {
				report(id, "禁止残留旧存储写锁 "+id.Name)
			}
		}
		return true
	})
	// 事务闭包内禁止同步路由调用
	checkNoSyncInTx := func(node ast.Node) {
		ast.Inspect(node, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			if sel, ok := call.Fun.(*ast.SelectorExpr); ok && bannedTxSyncCalls[sel.Sel.Name] {
				report(call, "事务内禁止调用 "+sel.Sel.Name)
			}
			if id, ok := call.Fun.(*ast.Ident); ok && bannedTxSyncCalls[id.Name] {
				report(call, "事务内禁止调用 "+id.Name)
			}
			return true
		})
	}
	ast.Inspect(file, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		name := ""
		if sel, ok := call.Fun.(*ast.SelectorExpr); ok {
			name = sel.Sel.Name
		}
		if name == "commitLocked" || name == "commitBootstrap" || name == "commitOffLoop" || name == "CommitTasks" {
			for _, arg := range call.Args {
				if _, ok := arg.(*ast.FuncLit); ok {
					checkNoSyncInTx(arg)
				}
			}
		}
		return true
	})
	// 禁止绕过事务直接写 Store（含变量别名与函数值间接调用）
	skipStoreWriteRule := strings.HasSuffix(fileName, "engine_tx.go")
	checkFuncBody := func(body *ast.BlockStmt) {
		if body == nil {
			return
		}
		aliases := map[string]string{}
		changed := true
		for changed {
			changed = false
			ast.Inspect(body, func(n ast.Node) bool {
				assign, ok := n.(*ast.AssignStmt)
				if !ok || len(assign.Lhs) != len(assign.Rhs) {
					return true
				}
				for i, lhs := range assign.Lhs {
					id, ok := lhs.(*ast.Ident)
					if !ok {
						continue
					}
					kind := classifyStoreAlias(assign.Rhs[i], aliases)
					if kind != "" && aliases[id.Name] != kind {
						aliases[id.Name] = kind
						changed = true
					}
				}
				return true
			})
		}
		ast.Inspect(body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			var method string
			switch fun := call.Fun.(type) {
			case *ast.SelectorExpr:
				if isStoreExpr(fun.X, aliases) {
					method = fun.Sel.Name
				}
			case *ast.Ident:
				if kind := aliases[fun.Name]; strings.HasPrefix(kind, "method:") {
					method = strings.TrimPrefix(kind, "method:")
				}
			}
			if method != "" && bannedStoreWrites[method] && !skipStoreWriteRule {
				report(call, "禁止绕过 runLoop 事务直接调用 Store."+method)
			}
			return true
		})
	}
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok {
			continue
		}
		checkFuncBody(fn.Body)
		if strings.HasSuffix(fn.Name.Name, "TxLocked") {
			checkNoSyncInTx(fn.Body)
		}
	}
	ast.Inspect(file, func(n ast.Node) bool {
		if lit, ok := n.(*ast.FuncLit); ok {
			checkFuncBody(lit.Body)
		}
		return true
	})
	return out
}

func classifyStoreAlias(expr ast.Expr, aliases map[string]string) string {
	for {
		p, ok := expr.(*ast.ParenExpr)
		if !ok {
			break
		}
		expr = p.X
	}
	if isStoreExpr(expr, aliases) {
		return "store"
	}
	if sel, ok := expr.(*ast.SelectorExpr); ok && isStoreExpr(sel.X, aliases) && bannedStoreWrites[sel.Sel.Name] {
		return "method:" + sel.Sel.Name
	}
	if id, ok := expr.(*ast.Ident); ok {
		return aliases[id.Name]
	}
	return ""
}

func isStoreExpr(expr ast.Expr, aliases map[string]string) bool {
	for {
		p, ok := expr.(*ast.ParenExpr)
		if !ok {
			break
		}
		expr = p.X
	}
	switch x := expr.(type) {
	case *ast.SelectorExpr:
		return x.Sel.Name == "store"
	case *ast.Ident:
		return aliases[x.Name] == "store"
	}
	return false
}

func TestB0SourceGuardEngineCodeClean(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range files {
		if strings.HasSuffix(name, "_test.go") {
			continue
		}
		raw, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		if violations := checkSourceViolation(name, string(raw)); len(violations) > 0 {
			for _, v := range violations {
				t.Errorf("%s:%d %s", v.File, v.Line, v.Msg)
			}
		}
	}
}

func TestB0SourceGuardRejectsCounterexamples(t *testing.T) {
	cases := map[string]string{
		"direct": `package engine
func bad(e *Engine, th protocol.Thread) { _ = e.store.UpsertThread(th) }`,
		"alias": `package engine
func bad(e *Engine, sf protocol.BotSurface) {
	st := e.store
	_ = st.UpsertSurface(sf)
}`,
		"methodValue": `package engine
func bad(e *Engine) {
	fn := e.store.CommitTasks
	_, _ = fn(nil)
}`,
		"chainedAlias": `package engine
func bad(e *Engine, th protocol.Thread) {
	a := e.store
	b := a
	_ = b.UpsertThread(th)
}`,
		"txSync": `package engine
func bad(e *Engine) {
	_ = e.commitLocked(func(s *txSession) error {
		e.doSync(func() {})
		return nil
	})
}`,
		"legacyLock": `package engine
func bad(e *Engine) { _ = e.taskStoreMu }`,
	}
	for name, src := range cases {
		if violations := checkSourceViolation(name+".go", src); len(violations) == 0 {
			t.Fatalf("反例 %s 应被源码守卫拦截", name)
		}
	}
}
