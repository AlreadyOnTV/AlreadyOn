package governor

import (
	"testing"

	"github.com/alreadyonapp/alreadyon/server/internal/metrics"
)

func sampleDisk(name string, busy float64, read, write uint64, latency float64) metrics.DiskSample {
	return metrics.DiskSample{Name: name, Utilization: &busy, ReadBytes: &read, WriteBytes: &write, ReadLatencyMS: &latency}
}

// Busy-time relief is limited to attributed reads; unrelated disks, competing
// I/O and memory pressure must still protect foreground work.
func TestDiskPressureDistinguishesBackgroundReads(t *testing.T) {
	const mb = 1 << 20
	for _, tc := range []struct {
		name  string
		disks []metrics.DiskSample
		reads []backgroundDiskRead
		want  bool
	}{
		{"own striped reads", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 0, 20), sampleDisk("b", 99, 100*mb, 0, 20)}, []backgroundDiskRead{{"a,b", 195 * mb}}, true},
		{"competing reads", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 0, 20)}, []backgroundDiskRead{{"a", 60 * mb}}, false},
		{"competing writes", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 20*mb, 20)}, []backgroundDiskRead{{"a", 100 * mb}}, false},
		{"unrelated busy disk", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 0, 20), sampleDisk("b", 90, mb, 0, 20)}, []backgroundDiskRead{{"a", 100 * mb}}, false},
		{"excessive latency", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 0, 55)}, []backgroundDiskRead{{"a", 100 * mb}}, false},
		{"unknown device counters", []metrics.DiskSample{{Name: "a", Utilization: sampleDisk("a", 95, 0, 0, 0).Utilization}}, []backgroundDiskRead{{"a", 100 * mb}}, false},
		{"overlapping groups", []metrics.DiskSample{sampleDisk("a", 100, 100*mb, 0, 20)}, []backgroundDiskRead{{"a", 100 * mb}, {"a,b", 100 * mb}}, false},
		{"idle or unrelated counters", []metrics.DiskSample{sampleDisk("a", 20, 100*mb, 0, 5)}, []backgroundDiskRead{{"a", 100 * mb}}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := backgroundOwnsBusyDisks(tc.disks, tc.reads); got != tc.want {
				t.Fatalf("own disk pressure = %t, want %t", got, tc.want)
			}
		})
	}
	if got := pressureReason(Sample{}, Sample{DiskUtil: 100}, 10, false, true); got != "" {
		t.Fatal("background disk demand stopped its own work", got)
	}
	if got := pressureReason(Sample{}, Sample{DiskUtil: 100, MemAvailable: 10, MemTotal: 100}, 10, false, true); got != LimitRAM {
		t.Fatal("disk ownership bypassed memory protection", got)
	}
}

func TestResponsiveSolidStateIsNotConsideredContended(t *testing.T) {
	const mb = 1 << 20
	d := sampleDisk("nvme0n1", 95, 0, 3*mb, 0)
	d.SolidState = true
	d.ReadLatencyMS = nil
	depth, write, flush := 2.5, 2.1, 4.2
	d.QueueDepth, d.WriteLatencyMS, d.FlushLatencyMS = &depth, &write, &flush
	if relieved, own := diskRelief(Sample{DiskUtil: 95, Disks: []metrics.DiskSample{d}}, nil); !relieved || own {
		t.Fatal("responsive SSD should permit cooperative work", relieved, own)
	}
	// A separate busy spinning disk still requires attribution or backoff.
	if relieved, _ := diskRelief(Sample{DiskUtil: 95, Disks: []metrics.DiskSample{d, sampleDisk("sda", 91, 100*mb, 0, 20)}}, nil); relieved {
		t.Fatal("responsive SSD hid unrelated HDD pressure")
	}
	if relieved, own := diskRelief(Sample{DiskUtil: 98, Disks: []metrics.DiskSample{d, sampleDisk("sda", 98, 100*mb, 0, 20)}}, []backgroundDiskRead{{"sda", 100 * mb}}); !relieved || !own {
		t.Fatal("responsive SSD and attributable HDD should proceed", relieved, own)
	}
	depth = 5
	if relieved, _ := diskRelief(Sample{DiskUtil: 95, Disks: []metrics.DiskSample{d}}, nil); relieved {
		t.Fatal("deep SSD queue ignored")
	}
	depth, flush = 2.5, 20
	if relieved, _ := diskRelief(Sample{DiskUtil: 95, Disks: []metrics.DiskSample{d}}, nil); relieved {
		t.Fatal("slow SSD flush ignored")
	}
	d.QueueDepth = nil
	if relieved, _ := diskRelief(Sample{DiskUtil: 95, Disks: []metrics.DiskSample{d}}, nil); relieved {
		t.Fatal("missing SSD telemetry bypassed the gate")
	}
}
