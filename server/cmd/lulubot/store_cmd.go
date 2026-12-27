package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/store"
)

// storeCmdUsage store 子命令帮助说明。
const storeCmdUsage = `用法：
  lulubot store export --to <dir> [--home <dir>]   单只读事务导出旧 JSON 布局（数据库回退用）
`

// runStore 分发 store 子命令。
func runStore(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, storeCmdUsage)
		return exitCodeOK
	}
	if args[0] != "export" {
		_, _ = fmt.Fprintf(stderr, "未知 store 子命令：%s\n%s", args[0], storeCmdUsage)
		return exitCodeErr
	}
	return runStoreExport(args[1:], stdout, stderr)
}

func runStoreExport(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("store export", flag.ContinueOnError)
	fs.SetOutput(stderr)
	toDir := fs.String("to", "", "导出目标目录（必填）")
	homeDir := fs.String("home", "", "本地数据目录（默认读取 LULUBOT_HOME 或 ~/.lulubot）")
	if err := parseInterspersedFlags(fs, args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n%s", fs.Args(), storeCmdUsage)
		return exitCodeErr
	}
	target := strings.TrimSpace(*toDir)
	if target == "" {
		_, _ = fmt.Fprintf(stderr, "请通过 --to 指定导出目录\n%s", storeCmdUsage)
		return exitCodeErr
	}
	st, err := store.Open(strings.TrimSpace(*homeDir), store.OpenOptions{Mode: store.OpenModeCLI, ReadOnly: true})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "打开数据库失败：%v\n", err)
		return exitCodeErr
	}
	defer st.Close()
	if err := st.ExportLegacyJSON(target); err != nil {
		_, _ = fmt.Fprintf(stderr, "导出旧 JSON 布局失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已导出旧 JSON 布局到 %s\n", target)
	return exitCodeOK
}
