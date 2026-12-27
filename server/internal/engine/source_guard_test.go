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

// terminalWriteMethods B1 终端写方法白名单：仅 Worker 文件与显式白名单函数允许调用。
var terminalWriteMethods = map[string]bool{
	"DispatchToTerminal": true, "Dispatch": true, "DispatchInitialTask": true,
	"SendNow": true, "InterruptTerminal": true, "StopTerminal": true, "StartTerminal": true,
	"PressKeys": true, "Answer": true, "EnsureSession": true, "StartSubagent": true,
}

// allowedTerminalWriteFuncs 允许直接调用终端写方法的显式函数白名单。
var allowedTerminalWriteFuncs = map[string]bool{
	"SubagentStart": true, "SubagentSend": true, "SubagentInterrupt": true,
	"stopSubagentWithBoundedContext": true, "reconcileOrphanTerminals": true,
}

// bannedLegacyIOIdents 旧线程 IO 与串行锁符号，B1 起彻底禁止残留。
var bannedLegacyIOIdents = map[string]bool{
	"threadOpMutex": true, "removeThreadOpMutex": true, "cleanupClosedThreadMutex": true,
	"sendInBackground": true, "spawnStopThreadRun": true, "spawnStopClosedThreadWhenIdle": true,
	"deliverDirectMessage": true, "stopThreadRunLocked": true,
}

// workerMirrorFields Worker 禁止读取的引擎业务镜像字段。
var workerMirrorFields = map[string]bool{
	"tasks": true, "threads": true, "bots": true, "projects": true, "surfaces": true,
	"schedules": true, "threadStatuses": true, "sessionTitles": true, "threadActivities": true,
	"readCursors": true, "taskSeqs": true, "lastCommitSeq": true, "workers": true,
	"activeAttempts": true, "stopWaiters": true, "activeTx": true,
}

// workerAllowedEngineCalls Worker 与 runLoop 交互的窄接口白名单。
var workerAllowedEngineCalls = map[string]bool{
	"claimAndMarkSending": true, "ensureSessionForJob": true, "failPendingDelivery": true,
	"executeDeliveryJob": true, "finishDeliveryJob": true, "validateAttemptBeforeIO": true,
	"supersedeSendingDelivery": true, "workerStartTerminal": true, "workerStopTerminal": true,
	"ensureThreadSessionForWorker": true,
}

// allowedSpawnFuncs e.spawn 白名单函数。
var allowedSpawnFuncs = map[string]bool{
	"New": true, "deleteBot": true, "kickThreadWorkerLocked": true, "launchStartupReconcile": true,
	"retryConfirmQuery": true, "retryInterruptQuery": true, "forwardReplyToIMIfNeededLocked": true,
	"forwardFailureToIMIfNeededLocked": true, "sendNewSurfaceToIMAsync": true, "patchSurfaceToIMAsync": true,
	"SubagentStart": true, "SubagentStop": true, "stopSubagent": true, "reclaimIdleSessionsLocked": true,
	"dispatchBarkNotificationLocked": true, "refreshShellAgentsAsync": true,
	"refreshAgentModelsForSnapshotAsync": true, "HandleRequest": true, "startFollowingEvents": true,
	"scheduleBotStateRefresh": true, "startScheduleLoop": true, "reloadSchedulesLocked": true,
	"refreshInitialSecretStatus": true, "clearWorkingBadgeIfIdleLocked": true,
	"breakPostReplyGraceLocked": true,
}

func isRuntimeExpr(expr ast.Expr, aliases map[string]bool) bool {
	for {
		p, ok := expr.(*ast.ParenExpr)
		if !ok {
			break
		}
		expr = p.X
	}
	switch x := expr.(type) {
	case *ast.SelectorExpr:
		return x.Sel.Name == "runtime"
	case *ast.Ident:
		return aliases[x.Name]
	}
	return false
}

func collectRuntimeAliases(body *ast.BlockStmt) map[string]bool {
	aliases := map[string]bool{}
	if body == nil {
		return aliases
	}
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
				if !ok || aliases[id.Name] {
					continue
				}
				if isRuntimeExpr(assign.Rhs[i], aliases) {
					aliases[id.Name] = true
					changed = true
				}
			}
			return true
		})
	}
	return aliases
}

func checkB1Violation(fileName, src string) []guardViolation {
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
	isWorkerFile := filepath.Base(fileName) == "engine_thread_worker.go"
	for _, decl := range file.Decls {
		fn, ok := decl.(*ast.FuncDecl)
		if !ok {
			continue
		}
		fnName := fn.Name.Name
		if fn.Body == nil {
			continue
		}
		// 旧 IO/锁符号彻底禁止
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			id, ok := n.(*ast.Ident)
			if !ok {
				return true
			}
			if bannedLegacyIOIdents[id.Name] ||
				strings.HasPrefix(id.Name, "verifyThreadSendOwnership") ||
				(strings.HasPrefix(id.Name, "deliver") && strings.HasSuffix(id.Name, "ToRuntime")) {
				report(id, "禁止残留旧线程 IO/锁符号 "+id.Name)
			}
			return true
		})
		// 终端写方法白名单（含运行时别名与方法值）
		runtimeAliases := collectRuntimeAliases(fn.Body)
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			sel, ok := n.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			if !terminalWriteMethods[sel.Sel.Name] || !isRuntimeExpr(sel.X, runtimeAliases) {
				return true
			}
			if isWorkerFile || allowedTerminalWriteFuncs[fnName] {
				return true
			}
			report(sel, "终端写方法 "+sel.Sel.Name+" 仅允许 Worker 与白名单函数调用")
			return true
		})
		// e.spawn 白名单
		ast.Inspect(fn.Body, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			sel, ok := call.Fun.(*ast.SelectorExpr)
			if !ok || sel.Sel.Name != "spawn" {
				return true
			}
			if !allowedSpawnFuncs[fnName] {
				report(call, "e.spawn 不在白名单函数 "+fnName)
			}
			return true
		})
		// Worker 文件纯净性
		if isWorkerFile {
			ast.Inspect(fn.Body, func(n ast.Node) bool {
				switch node := n.(type) {
				case *ast.SelectorExpr:
					if id, ok := node.X.(*ast.Ident); ok && id.Name == "e" {
						if workerMirrorFields[node.Sel.Name] {
							report(node, "Worker 禁止读取引擎镜像字段 e."+node.Sel.Name)
						}
						if node.Sel.Name == "doSync" || node.Sel.Name == "doAsync" || node.Sel.Name == "spawn" {
							report(node, "Worker 禁止同步/异步路由调用 "+node.Sel.Name)
						}
					}
					if strings.HasSuffix(node.Sel.Name, "Locked") {
						report(node, "Worker 禁止调用 *Locked 方法 "+node.Sel.Name)
					}
				case *ast.CallExpr:
					if sel, ok := node.Fun.(*ast.SelectorExpr); ok {
						if id, ok := sel.X.(*ast.Ident); ok && id.Name == "e" {
							name := sel.Sel.Name
							if name != "runtime" && name != "ctx" && !workerAllowedEngineCalls[name] && !strings.HasSuffix(name, "Locked") {
								report(node, "Worker 禁止通过窄接口以外的方法交互 "+name)
							}
						}
					}
				}
				return true
			})
		}
	}
	return out
}

func TestB1SourceGuardEngineCodeClean(t *testing.T) {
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
		if violations := checkB1Violation(name, string(raw)); len(violations) > 0 {
			for _, v := range violations {
				t.Errorf("%s:%d %s", v.File, v.Line, v.Msg)
			}
		}
	}
}

func TestB1SourceGuardRejectsCounterexamples(t *testing.T) {
	cases := map[string]string{
		"terminalDirect": `package engine
func bad(e *Engine, ctx context.Context) {
	_ = e.runtime.Dispatch(ctx, "t", "", "", "m")
}`,
		"terminalAlias": `package engine
func bad(e *Engine, ctx context.Context) {
	r := e.runtime
	_ = r.StopTerminal(ctx, "t")
}`,
		"terminalMethodValue": `package engine
func bad(e *Engine) {
	fn := e.runtime.PressKeys
	_ = fn
}`,
		"legacySendInBackground": `package engine
func bad() { sendInBackground() }`,
		"legacyVerifyOwnership": `package engine
func bad() { verifyThreadSendOwnershipX() }`,
		"legacyDeliverRuntime": `package engine
func bad() { deliverTaskToRuntime() }`,
		"spawnUnlisted": `package engine
func bad(e *Engine) { e.spawn(func(ctx context.Context) {}) }`,
	}
	for name, src := range cases {
		if violations := checkB1Violation(name+".go", src); len(violations) == 0 {
			t.Fatalf("B1 反例 %s 应被源码守卫拦截", name)
		}
	}
	workerCases := map[string]string{
		"mirrorRead": `package engine
func bad(e *Engine) { _ = e.tasks }`,
		"doSync": `package engine
func bad(e *Engine) { e.doSync(func() {}) }`,
		"lockedCall": `package engine
func bad(e *Engine) { e.kickThreadWorkerLocked("t") }`,
		"spawn": `package engine
func bad(e *Engine) { e.spawn(func(ctx context.Context) {}) }`,
		"wideMethod": `package engine
func bad(e *Engine) { e.findThreadLocked("t") }`,
	}
	for name, src := range workerCases {
		if violations := checkB1Violation("engine_thread_worker.go", src); len(violations) == 0 {
			t.Fatalf("Worker 纯净性反例 %s 应被源码守卫拦截", name)
		}
	}
}
