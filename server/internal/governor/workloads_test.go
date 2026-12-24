package governor

import (
	"context"
	"errors"
	"testing"
	"time"
)

// The same host sample can stop one resource class and leave another eligible.
func TestResourcePressureYieldsOnlyAffectedWork(t *testing.T) {
	g := newGovernor(8, 8)
	g.allowance = 8
	SetDefault(g)
	t.Cleanup(func() { SetDefault(nil) })
	tick := func(sample Sample) {
		g.mu.Lock()
		defer g.mu.Unlock()
		g.updateWorkloadsLocked(sample, 20, 0, time.Second, false, false, false)
		g.applyLocked()
		g.signalLocked()
	}
	tick(Sample{NetworkMbps: 780})
	tick(Sample{NetworkMbps: 780})
	d := Snapshot()
	if d.Workloads[workloadIndex(PriorityMetadata)].Limit != LimitNetwork || d.Workloads[workloadIndex(PriorityLow)].Allowed == 0 {
		t.Fatalf("network pressure spilled into media analysis: %+v", d)
	}
	tick(Sample{DiskUtil: 95})
	tick(Sample{DiskUtil: 95})
	d = Snapshot()
	if d.Workloads[workloadIndex(PriorityLibrary)].Limit != LimitDisk || d.Workloads[workloadIndex(PriorityMetadata)].Allowed == 0 {
		t.Fatalf("disk pressure spilled into metadata: %+v", d)
	}
	want, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	if _, err := g.Acquire(want, PriorityLow); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("disk-intensive work remained eligible: %v", err)
	}
	metadata, err := g.Acquire(t.Context(), PriorityMetadata)
	if err != nil {
		t.Fatal(err)
	}
	defer metadata.Release()
	tick(Sample{MemAvailable: 10, MemTotal: 100})
	if d := Snapshot(); d.Workloads[workloadIndex(PriorityMetadata)].Limit != LimitRAM {
		t.Fatalf("RAM pressure did not halt metadata: %+v", d)
	}
}

func TestMetadataPacingAttributesItsOwnTransfers(t *testing.T) {
	g := newGovernor(4, 4)
	g.allowance = 4
	g.networkBytes.Store(70_000_000)
	g.updateWorkloadsLocked(Sample{NetworkMbps: 800}, 10, 0, time.Second, false, false, false)
	if g.host.ProtectedNetworkMbps != 240 || g.host.NetworkAllowanceMbps != 510 || g.targetLocked(PriorityMetadata) == 0 {
		t.Fatalf("background transfers starved their own budget: %+v", g.host)
	}
}

func TestBenchmarkSampleDiscardsAWindowInterruptedByDisk(t *testing.T) {
	g := newGovernor(4, 4)
	g.allowance = 4
	SetDefault(g)
	t.Cleanup(func() { SetDefault(nil) })
	g.updateWorkloadsLocked(Sample{}, 10, 0, time.Second, false, false, false)
	valid := BenchmarkSample()
	if !valid() {
		t.Fatal("quiet benchmark should be eligible")
	}
	g.updateWorkloadsLocked(Sample{DiskUtil: 99}, 10, 0, time.Second, false, false, false)
	g.updateWorkloadsLocked(Sample{}, 10, 0, time.Second, false, false, false)
	g.updateWorkloadsLocked(Sample{}, 10, 0, time.Second, false, false, false)
	if valid() {
		t.Fatal("a quiet final reading cannot rescue a contaminated measurement")
	}
}
