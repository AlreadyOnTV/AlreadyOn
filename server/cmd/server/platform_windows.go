//go:build windows

// Platform: Windows.

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"syscall"

	"github.com/alreadyonapp/alreadyon/server/internal/winsys"
	"golang.org/x/sys/windows"
)

// platformStart lets bundled ffmpeg.exe/ffprobe.exe beside the server win over
// any other copy on PATH (Go's LookPath ignores the current directory) and ties
// FFmpeg children to the server's lifetime.
func platformStart() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	if err := os.Setenv("PATH", filepath.Dir(exe)+string(os.PathListSeparator)+os.Getenv("PATH")); err != nil {
		return err
	}
	return winsys.KillChildrenOnExit()
}

// restartProcess starts a replacement server outside this process's
// kill-on-close job and exits. Windows cannot exec in place.
func restartProcess() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	cmd := exec.Command(exe, os.Args[1:]...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_BREAKAWAY_FROM_JOB}
	if err := cmd.Start(); err != nil {
		return err
	}
	os.Exit(0)
	return nil
}
