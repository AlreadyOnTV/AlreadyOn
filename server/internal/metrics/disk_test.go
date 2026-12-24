package metrics

// Physical-disk busy time now feeds only the background governor.
import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func diskstats(name string, busy uint64) string {
	return fmt.Sprintf("8 0 %s 0 0 0 0 0 0 0 0 0 %d 0\n", name, busy)
}
func TestDiskBusyTimeAndMissingResetSamples(t *testing.T) {
	var d diskCounter
	now := time.Unix(1800000000, 0)
	devices := map[string]string{"sda": "8:0:1", "nvme0n1": "259:0:2"}
	read := func(at time.Time, raw string) []DiskSample { return d.sample(at, devices, raw) }
	first := read(now, diskstats("sda", 100)+diskstats("nvme0n1", 500))
	if len(first) != 2 || first[0].Utilization != nil || first[1].Utilization != nil {
		t.Fatal(first)
	}
	got := read(now.Add(2*time.Second), diskstats("sda", 1100)+diskstats("nvme0n1", 500))
	if *got[0].Utilization != 0 || *got[1].Utilization != 50 {
		t.Fatal(got)
	}
	got = read(now.Add(3*time.Second), diskstats("sda", 10))
	if got[0].Utilization != nil || got[1].Utilization != nil {
		t.Fatal("missing or reset counters must be null", got)
	}
	got = read(now.Add(4*time.Second), diskstats("sda", 5010)+diskstats("nvme0n1", 600))
	if got[0].Utilization != nil || *got[1].Utilization != 100 {
		t.Fatal("reappearing device baseline or clamp", got)
	}
	devices["sda"] = "8:0:99"
	got = read(now.Add(5*time.Second), diskstats("sda", 6010))
	if got[1].Utilization != nil {
		t.Fatal("replaced disk reused baseline")
	}
	got = read(now.Add(40*time.Second), diskstats("sda", 7010))
	if got[1].Utilization != nil {
		t.Fatal("long sample gap should be missing")
	}
	got = read(now.Add(40*time.Second), diskstats("sda", 8010))
	if got[1].Utilization != nil {
		t.Fatal("nonpositive interval should be missing")
	}
}

func TestDiskReadIntervalsAndCounterReset(t *testing.T) {
	var d diskCounter
	now := time.Unix(1800000000, 0)
	devices := map[string]string{"sda": "8:0:1"}
	// The physical sector counters use 512-byte units even on 4 KiB devices.
	d.sample(now, devices, "8 0 sda 10 0 1000 100 5 0 100 50 0 100 0\n")
	got := d.sample(now.Add(time.Second), devices, "8 0 sda 20 0 3000 300 6 0 150 60 0 1000 0\n")[0]
	if got.ReadBytes == nil || *got.ReadBytes != 2000*512 || got.WriteBytes == nil || *got.WriteBytes != 50*512 || got.ReadLatencyMS == nil || *got.ReadLatencyMS != 20 || *got.Utilization != 90 {
		t.Fatalf("unexpected disk interval: %+v", got)
	}
	got = d.sample(now.Add(2*time.Second), devices, "8 0 sda 1 0 10 5 1 0 5 3 0 1100 0\n")[0]
	if got.ReadBytes != nil || got.WriteBytes != nil || got.ReadLatencyMS != nil {
		t.Fatal("reset I/O counters were reused", got)
	}
}

func TestDiskQueueAndFlushLatency(t *testing.T) {
	var d diskCounter
	now := time.Unix(1800000000, 0)
	devices := map[string]string{"nvme0n1": "259:0:1"}
	// Linux reports write and flush completion latency separately and weighted
	// busy milliseconds can exceed wall time with multiple requests in flight.
	d.sample(now, devices, "259 0 nvme0n1 0 0 0 0 10 0 100 20 0 100 200 0 0 0 0 5 20\n")
	got := d.sample(now.Add(time.Second), devices, "259 0 nvme0n1 0 0 0 0 110 0 500 220 0 1050 2700 0 0 0 0 55 220\n")[0]
	if got.QueueDepth == nil || *got.QueueDepth != 2.5 || got.WriteLatencyMS == nil || *got.WriteLatencyMS != 2 || got.FlushLatencyMS == nil || *got.FlushLatencyMS != 4 {
		t.Fatalf("unexpected queue and latency counters: %+v", got)
	}
}
func TestPhysicalDiskSelection(t *testing.T) {
	root := t.TempDir()
	for _, name := range []string{"sda", "sda1", "nvme0n1", "mmcblk0", "mmcblk0boot0", "loop0", "md0", "dm-0"} {
		base := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Join(base, "slaves"), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(base, "dev"), []byte("8:0"), 0644); err != nil {
			t.Fatal(err)
		}
		if name != "loop0" {
			if err := os.Mkdir(filepath.Join(base, "device"), 0755); err != nil {
				t.Fatal(err)
			}
		}
		if name == "sda1" {
			if err := os.WriteFile(filepath.Join(base, "partition"), []byte("1"), 0644); err != nil {
				t.Fatal(err)
			}
		}
		if name == "md0" || name == "dm-0" {
			if err := os.Mkdir(filepath.Join(base, "slaves", "sda"), 0755); err != nil {
				t.Fatal(err)
			}
		}
	}
	got := physicalDisks(root)
	if len(got) != 3 || got["sda"] == "" || got["nvme0n1"] == "" || got["mmcblk0"] == "" {
		t.Fatal(got)
	}
}
