//go:build windows

// Platform: Windows native counters; uses only temporary storage.
package metrics

import (
	"testing"
	"time"
)

func TestWindowsSampler(t *testing.T) {
	s := NewSampler(t.TempDir())
	defer s.Close()
	s.Read(time.Now())
	time.Sleep(1100 * time.Millisecond)
	p := s.Read(time.Now())
	if p.CPU == nil || *p.CPU < 0 || *p.CPU > 100 || len(p.CPUCores) == 0 {
		t.Fatalf("invalid processor utilization: %+v", p)
	}
	if p.CPULoad != nil || p.CPUPressure != nil || p.IOPressure != nil {
		t.Fatal("Windows must not invent Linux load or pressure counters")
	}
	if p.MemoryUsedBytes == nil || p.MemoryLimitBytes == nil ||
		*p.MemoryUsedBytes > *p.MemoryLimitBytes || *p.MemoryLimitBytes <= 0 {
		t.Fatal("physical memory counters unavailable or invalid")
	}
	if p.DiskTotalBytes == nil || *p.DiskTotalBytes <= 0 {
		t.Fatal("temporary filesystem capacity unavailable")
	}
	if p.NetworkInterface == "" || p.IngressMbps == nil || p.EgressMbps == nil {
		t.Fatal("default network adapter counters unavailable")
	}
}
