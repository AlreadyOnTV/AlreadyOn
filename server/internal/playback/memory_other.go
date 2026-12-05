//go:build !linux && !windows

// Platform: unsupported fallback.

package playback

// memoryAvailable is unknown on unsupported platforms.
func memoryAvailable() uint64 { return 0 }
