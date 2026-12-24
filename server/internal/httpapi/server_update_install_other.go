//go:build !linux

package httpapi

import "errors"

// Windows and other platforms offer signed discovery until they have a
// separately authorized installer process.
func nativeGuideUpdateSource(source signedGuideUpdates) guideUpdateSource { return source }

func RunNativeUpdateWorker() error {
	return errors.New("native update installation is unavailable on this platform")
}
