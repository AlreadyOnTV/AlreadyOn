//go:build !windows

package playback

// Playlist replacement on other platforms has no Windows sharing error to retry.
func playlistSharingViolation(error) bool { return false }
