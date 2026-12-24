//go:build !windows

package httpapi

import "errors"

// On Linux the packaged systemd socket provides the OS administrator's opt-in.
func ConfigureNativeUpdateWorker(bool) error {
	return errors.New("use the platform service manager to configure native updates")
}
