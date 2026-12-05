//go:build !windows

// Platform: Linux (native and Docker) and development hosts.

package config

// hostTimeZone is empty: Linux packages and the image configure TZ explicitly.
func hostTimeZone() string { return "" }
