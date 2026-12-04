//go:build windows

// Platform: Windows.

package playback

import "github.com/alreadyonapp/alreadyon/server/internal/winsys"

// memoryAvailable reports available physical memory; 0 when unknown.
func memoryAvailable() uint64 {
	available, _, err := winsys.Memory()
	if err != nil {
		return 0
	}
	return available
}
