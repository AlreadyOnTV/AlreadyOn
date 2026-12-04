//go:build !windows

// Platform: Linux (native DEB/RPM service and the Docker image).

package httpapi

// defaultBrowsePath is the image's conventional media mount.
func defaultBrowsePath() string { return "/data/media/" }
