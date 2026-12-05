package config

import (
	"os"
	"path/filepath"
	"testing"
)

// Relocatable Windows placeholders must not rewrite ordinary Linux paths.
func TestExpandPath(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if resolved, err := filepath.EvalSymlinks(exe); err == nil {
		exe = resolved
	}
	t.Setenv("ProgramData", filepath.Join("C:", "ProgramData"))
	for in, want := range map[string]string{
		"/var/lib/alreadyon":      "/var/lib/alreadyon",
		"./data":                  "./data",
		"{exe}/web":               filepath.Join(filepath.Dir(exe), "web"),
		`{exe}\openapi.yaml`:      filepath.Join(filepath.Dir(exe), "openapi.yaml"),
		"{programdata}/AlreadyOn": filepath.Join("C:", "ProgramData", "AlreadyOn"),
		"{unknown}/x":             "{unknown}/x",
		"web/{exe}":               "web/{exe}",
	} {
		if got := ExpandPath(in); got != want {
			t.Errorf("ExpandPath(%q) = %q, want %q", in, got, want)
		}
	}
}
