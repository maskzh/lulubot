package main

import (
	"bytes"
	"flag"
	"strings"
	"testing"
)

func TestCLIHelpAndSkill(t *testing.T) {
	cases := [][]string{
		{"status", "--help"},
		{"tasks", "-h"},
		{"send", "--help"},
		{"settings", "--help"},
		{"settings", "set", "--help"},
		{"bot", "--help"},
		{"bot", "list", "--help"},
		{"bot", "export", "-h"},
		{"agent", "update", "--help"},
		{"task", "retry", "--help"},
		{"chat", "history", "--help"},
		{"surface", "submit", "--help"},
		{"subagent", "list", "--help"},
		{"schedule", "create", "--help"},
		{"tailnet", "status", "--help"},
		{"artifact", "list", "--help"},
		{"reload", "--help"},
		{"refresh", "--help"},
		{"stop", "--help"},
		{"transcribe", "--help"},
		{"project", "--help"},
		{"thread", "--help"},
		{"mcp", "call", "--help"},
		{"server", "--help"},
		{"hook", "--help"},
		{"statusline", "--help"},
	}
	for _, args := range cases {
		var out, errBuf bytes.Buffer
		code := runWithIO(args, strings.NewReader(""), &out, &errBuf)
		if code != exitCodeOK {
			t.Fatalf("%v 应返回 0，实际 %d stderr=%s", args, code, errBuf.String())
		}
		if !strings.Contains(out.String(), "用法") && !strings.Contains(out.String(), "lulubot ") {
			t.Fatalf("%v 未输出帮助内容: %q", args, out.String())
		}
	}

	// --skill 输出完整清单并强调写操作全量提交
	var out, errBuf bytes.Buffer
	if code := runWithIO([]string{"--skill"}, strings.NewReader(""), &out, &errBuf); code != exitCodeOK {
		t.Fatalf("--skill 失败 code=%d stderr=%s", code, errBuf.String())
	}
	skill := out.String()
	for _, want := range []string{
		"整份对象提交", "不支持增量", "last-write-wins", "settings set", "schedule create", "bot update", "surface submit",
		"thread list", "thread create", "project show", "project create", "send --thread", "bot im set", "bot im test",
		"bot refresh-usage", "chat open-rex",
	} {
		if !strings.Contains(skill, want) {
			t.Fatalf("--skill 缺少 %q", want)
		}
	}

	// 消息正文里的 --help 不能被当成帮助标志吞掉
	var helpOut bytes.Buffer
	if printCommandHelp("send", []string{"Lulu", "--help"}, &helpOut) {
		t.Fatal("send 后带消息时不应触发帮助")
	}
	if printCommandHelp("bot", []string{"answer", "Lulu", "--help"}, &helpOut) {
		t.Fatal("bot answer 消息内容为 --help 时不应触发帮助")
	}
	if !printCommandHelp("bot", []string{"update", "--help"}, &helpOut) {
		t.Fatal("bot update --help 应触发帮助")
	}
}

func TestParseInterspersedFlags(t *testing.T) {
	fs := flag.NewFlagSet("test", flag.ContinueOnError)
	out := fs.String("o", "", "")
	flagBool := fs.Bool("b", false, "")
	if err := parseInterspersedFlags(fs, []string{"bot-name", "-o", "file.tgz", "--b"}); err != nil {
		t.Fatalf("解析失败: %v", err)
	}
	if *out != "file.tgz" || !*flagBool || fs.NArg() != 1 || fs.Arg(0) != "bot-name" {
		t.Fatalf("解析结果不符: out=%q bool=%v args=%v", *out, *flagBool, fs.Args())
	}
}
