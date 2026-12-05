//go:build !windows

// Platform: Linux packages and Docker (the documented /data/media mount).

package library

func defaultMediaRoot() string { return "/data/media" }
