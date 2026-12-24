//go:build !linux && !windows

package httpapi

import "errors"

// Hosts with no packaged installer can still use discovery.
func nativeGuideUpdateSource(source signedGuideUpdates) guideUpdateSource { return source }

func RunNativeUpdateWorker() error {
	return errors.New("native update installation is unavailable on this platform")
}
