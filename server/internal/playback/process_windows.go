//go:build windows

// Platform: Windows.

package playback

import "os/exec"

// Encoders inherit the server's kill-on-close job object (installed at startup
// by winsys.KillChildrenOnExit), so they stop if the server crashes, as Linux
// Pdeathsig does. CommandContext still handles normal cancellation.
func configureProcess(*exec.Cmd) {}
