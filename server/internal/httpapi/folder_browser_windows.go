//go:build windows

// Platform: Windows.

package httpapi

import "os"

// defaultBrowsePath is the system drive root; other drives and UNC shares
// can be entered in the browser's address field.
func defaultBrowsePath() string {
	if drive := os.Getenv("SystemDrive"); drive != "" {
		return drive + `\`
	}
	return `C:\`
}
