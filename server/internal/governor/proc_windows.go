//go:build windows

// Platform: Windows.

package governor

import (
	"fmt"
	"sync"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/metrics"
	"github.com/alreadyonapp/alreadyon/server/internal/winsys"
)

var resourceReader struct {
	sync.Mutex
	sampler metrics.ResourceSampler
}

// ReadProc combines host CPU times (100 ns units) and physical memory with
// physical-disk busy time and default-interface throughput. Windows exposes no
// I/O wait or swap-in/out page counters here, so IOWait and swap stay zero and
// the available-memory floor alone guards against paging.
func ReadProc() (Sample, error) {
	busy, total, err := winsys.SystemTimes()
	if err != nil {
		return Sample{}, err
	}
	s := Sample{Busy: busy, Total: total}
	available, memTotal, err := winsys.Memory()
	if err != nil || memTotal == 0 {
		return s, fmt.Errorf("host memory metrics unavailable: %v", err)
	}
	s.MemAvailable, s.MemTotal = available/1024, memTotal/1024
	resourceReader.Lock()
	s.DiskUtil, s.NetworkMbps, s.Disks = resourceReader.sampler.Read(time.Now())
	resourceReader.Unlock()
	return s, nil
}

// Windows has no process groups; each governed FFmpeg/ffprobe is one process
// started by RunCommand, so its PID is suspended and resumed directly.
func pauseGroup(pid int)  { _ = winsys.SuspendProcess(pid) }
func resumeGroup(pid int) { _ = winsys.ResumeProcess(pid) }
