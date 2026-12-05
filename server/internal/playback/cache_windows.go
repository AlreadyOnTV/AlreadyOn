//go:build windows

// Platform: Windows.

package playback

import (
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/windows"
)

// lockCache holds an exclusive byte-range lock, the counterpart of flock on
// Linux. Windows releases it automatically if the server exits or crashes.
func lockCache(root string) (func() error, error) {
	f, err := os.OpenFile(filepath.Join(root, ".lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	var overlapped windows.Overlapped
	if err := windows.LockFileEx(windows.Handle(f.Fd()), windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &overlapped); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("playback: cache already in use: %w", err)
	}
	return f.Close, nil
}
