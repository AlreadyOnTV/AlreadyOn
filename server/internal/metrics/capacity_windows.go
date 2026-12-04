//go:build windows

// Platform: Windows.

package metrics

import "github.com/alreadyonapp/alreadyon/server/internal/winsys"

// capacity matches df on the volume (or UNC share) containing path; dev is the
// volume serial so folders sharing one volume are counted once.
func capacity(path string) (used, total int64, dev uint64, ok bool) {
	return winsys.Capacity(path)
}
