//go:build !linux && !windows

// Platform: Development systems without native AlreadyOn packages.
package httpapi

func serverInstallationType(_, _ string) string { return "unsupported" }
