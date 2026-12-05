//go:build windows

// Platform: Windows.

package governor

import (
	"context"
	"os/exec"
	"syscall"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/winsys"
	"golang.org/x/sys/windows"
)

// LowPriority builds a background command in the idle CPU priority class; its
// I/O priority is lowered to very low once RunCommand has started it.
func LowPriority(ctx context.Context, name string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, name, args...)
	_ = lowerPriority(cmd)
	return cmd
}

// LowPriorityBestEffort matches LowPriority; Windows needs no helper tools.
func LowPriorityBestEffort(ctx context.Context, name string, args ...string) *exec.Cmd {
	return LowPriority(ctx, name, args...)
}

func lowerPriority(cmd *exec.Cmd) error {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.CreationFlags |= windows.IDLE_PRIORITY_CLASS
	return nil
}

// configureCommand keeps the console hidden for service and tray launches.
// Children inherit the server's kill-on-close job object (see
// winsys.KillChildrenOnExit), the counterpart of Linux Pdeathsig.
func configureCommand(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.HideWindow = true
	cmd.SysProcAttr.CreationFlags |= windows.CREATE_NO_WINDOW
	cmd.WaitDelay = 2 * time.Second
}

// afterStart lowers I/O priority for idle-class commands. Windows inherits
// I/O priority from neither nice nor the CPU class, so it is set explicitly.
func afterStart(cmd *exec.Cmd) {
	if cmd.SysProcAttr != nil && cmd.SysProcAttr.CreationFlags&windows.IDLE_PRIORITY_CLASS != 0 {
		_ = winsys.SetVeryLowIOPriority(cmd.Process.Pid)
	}
}
