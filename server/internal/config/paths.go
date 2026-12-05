package config

import (
	"os"
	"path/filepath"
	"strings"
)

// ExpandPath resolves the placeholders that let one relocatable build find its
// files, used by the Windows installer's link-time paths:
//
//	{exe}          directory containing the running executable
//	{programdata}  %ProgramData% (machine-wide application data on Windows)
//
// Only a leading placeholder is expanded, and paths without one are returned
// unchanged, so Linux and Docker builds keep their absolute FHS paths.
func ExpandPath(path string) string {
	name, rest, ok := strings.Cut(path, "}")
	if !ok || !strings.HasPrefix(name, "{") {
		return path
	}
	var base string
	switch name[1:] {
	case "exe":
		exe, err := os.Executable()
		if err != nil {
			return path
		}
		if resolved, err := filepath.EvalSymlinks(exe); err == nil {
			exe = resolved
		}
		base = filepath.Dir(exe)
	case "programdata":
		base = os.Getenv("ProgramData")
		if base == "" {
			return path
		}
	default:
		return path
	}
	return filepath.Join(base, strings.TrimLeft(rest, `/\`))
}
