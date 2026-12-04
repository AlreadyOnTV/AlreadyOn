//go:build windows

// Platform: Windows. Public Videos is readable by the NT SERVICE\AlreadyOn
// account, and the installer creates the default folders there.

package library

import (
	"os"
	"path/filepath"
)

func defaultMediaRoot() string {
	public := os.Getenv("PUBLIC")
	if public == "" {
		public = filepath.Join(os.Getenv("SystemDrive")+`\`, "Users", "Public")
	}
	return filepath.Join(public, "Videos", "AlreadyOn")
}
