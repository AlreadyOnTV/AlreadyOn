//go:build linux

// Platform: Linux (native DEB/RPM service and the Docker image).

package governor

import (
	"context"
	"os/exec"
	"syscall"
	"time"
)

// LowPriority builds a background command at nice 19 and the idle I/O class.
// nice and ionice exec the command in place, so its PID is still the tool's.
func LowPriority(ctx context.Context, name string, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, "nice", append([]string{"-n", "19", "ionice", "-c", "3", name}, args...)...)
}

// LowPriorityBestEffort is LowPriority for calibration helpers that must still
// run, at normal priority, when nice or ionice is absent.
func LowPriorityBestEffort(ctx context.Context, name string, args ...string) *exec.Cmd {
	if nice, err := exec.LookPath("nice"); err == nil {
		if io, err := exec.LookPath("ionice"); err == nil {
			return exec.CommandContext(ctx, nice, append([]string{"-n", "19", io, "-c", "3", name}, args...)...)
		}
		return exec.CommandContext(ctx, nice, append([]string{"-n", "19", name}, args...)...)
	}
	return exec.CommandContext(ctx, name, args...)
}

// lowerPriority wraps an unwrapped command in nice/ionice; commands already
// built by LowPriority are not wrapped twice.
func lowerPriority(cmd *exec.Cmd) error {
	if cmd.Args[0] == "nice" {
		return nil
	}
	path, err := exec.LookPath("nice")
	if err != nil {
		return err
	}
	cmd.Args = append([]string{"nice", "-n", "19", "ionice", "-c", "3"}, cmd.Args...)
	cmd.Path = path
	return nil
}

// afterStart has nothing to do: nice/ionice set both priorities at exec.
func afterStart(*exec.Cmd) {}

func configureCommand(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = 2 * time.Second
}
