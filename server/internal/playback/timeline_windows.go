package playback

import (
	"errors"

	"golang.org/x/sys/windows"
)

// File replacement can block an open on Windows until the rename handle closes.
func playlistSharingViolation(err error) bool {
	return errors.Is(err, windows.ERROR_SHARING_VIOLATION)
}
