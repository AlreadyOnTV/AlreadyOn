//go:build !linux && !windows

// Platform: unsupported fallback.

package governor

import (
	"context"
	"os/exec"
)

func LowPriority(ctx context.Context, name string, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, name, args...)
}

func LowPriorityBestEffort(ctx context.Context, name string, args ...string) *exec.Cmd {
	return exec.CommandContext(ctx, name, args...)
}

func lowerPriority(*exec.Cmd) error { return nil }
func afterStart(*exec.Cmd)          {}

// Unsupported platforms do not admit production background work.
func configureCommand(cmd *exec.Cmd) {}
