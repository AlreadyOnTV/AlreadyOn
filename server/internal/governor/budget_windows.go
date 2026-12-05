//go:build windows

// Platform: Windows.

package governor

import (
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/winsys"
)

func processCPU(pid int) (time.Duration, error) { return winsys.ProcessCPU(pid) }
