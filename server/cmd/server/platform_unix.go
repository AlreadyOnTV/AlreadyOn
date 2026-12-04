//go:build unix

// Platform: Linux (native DEB/RPM service and the Docker image); other Unix
// systems are development-only.

package main

import (
	"os"
	"syscall"
)

func platformStart() error { return nil }

// runAsService reports false: systemd and Docker run the console server.
func runAsService() bool { return false }

// restartProcess starts the server again in place. The process ID is kept, so
// systemd and a container's PID 1 both see the same running server.
func restartProcess() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	return syscall.Exec(exe, os.Args, os.Environ())
}
