package main

import (
	"slices"
	"testing"
)

// Windows subcommands and Linux executable aliases must dispatch to the same tools.
func TestAdminTool(t *testing.T) {
	for _, tc := range []struct {
		args     []string
		tool     string
		toolArgs []string
	}{
		{[]string{"/usr/bin/alreadyon-reset-password", "-username", "a"}, "alreadyon-reset-password", []string{"/usr/bin/alreadyon-reset-password", "-username", "a"}},
		{[]string{"alreadyon-tls.EXE", "health"}, "alreadyon-tls", []string{"alreadyon-tls.EXE", "health"}},
		{[]string{"alreadyon.exe", "reset-password", "-password-stdin"}, "alreadyon-reset-password", []string{"alreadyon-reset-password", "-password-stdin"}},
		{[]string{"alreadyon.exe", "access-key", "name"}, "alreadyon-access-key", []string{"alreadyon-access-key", "name"}},
		{[]string{"alreadyon-server"}, "", []string{"alreadyon-server"}},
		{[]string{"alreadyon.exe", "unknown"}, "", []string{"alreadyon.exe", "unknown"}},
	} {
		tool, args := adminTool(tc.args)
		if tool != tc.tool || !slices.Equal(args, tc.toolArgs) {
			t.Errorf("adminTool(%q) = %q, %q; want %q, %q", tc.args, tool, args, tc.tool, tc.toolArgs)
		}
	}
}
