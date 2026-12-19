package main

import (
	"bytes"
	"testing"
)

func TestCLIVersion(t *testing.T) {
	original := version
	version = "1.2.3"
	t.Cleanup(func() { version = original })

	for _, arg := range []string{"--version", "-version", "version"} {
		var stdout, stderr bytes.Buffer
		if code := runWithIO([]string{arg}, nil, &stdout, &stderr); code != exitCodeOK {
			t.Fatalf("%s exit code = %d, want %d", arg, code, exitCodeOK)
		}
		if got, want := stdout.String(), "lulubot 1.2.3\n"; got != want {
			t.Fatalf("%s stdout = %q, want %q", arg, got, want)
		}
	}
}
