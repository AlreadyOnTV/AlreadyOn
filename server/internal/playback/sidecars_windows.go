//go:build windows

// Platform: Windows.

package playback

import "os"

const sidecarsSupported = true

// openSidecar refuses symlinks and junctions (reparse points) before opening.
// cues then requires os.SameFile (volume serial and file index) against the
// listed entry, so a file swapped in between the checks is rejected.
func openSidecar(root *os.Root, name string) (*os.File, error) {
	info, err := root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errInvalidSidecar
	}
	return root.Open(name)
}

// Windows FileInfo carries no file index until os.SameFile loads it, so the
// cache key relies on the path, size and modification time.
func sidecarFileID(os.FileInfo) string { return "" }
