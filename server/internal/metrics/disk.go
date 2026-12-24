package metrics

import (
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Disk utilization is elapsed time with I/O in progress, not space used or a
// universal saturation measure (especially for parallel devices such as NVMe).
type DiskSample struct {
	Name        string   `json:"name"`
	Utilization *float64 `json:"utilization"`
	// These interval counters are used internally for background read ownership.
	// Windows and unreadable/reset samples leave them unavailable.
	ReadBytes, WriteBytes *uint64  `json:"-"`
	ReadLatencyMS         *float64 `json:"-"`
	WriteLatencyMS        *float64 `json:"-"`
	FlushLatencyMS        *float64 `json:"-"`
	QueueDepth            *float64 `json:"-"`
	SolidState            bool     `json:"-"`
}
type diskReading struct {
	identity                  string
	busy                      uint64
	readSectors, writeSectors uint64
	readOps, readTime         uint64
	writeOps, writeTime       uint64
	flushOps, flushTime       uint64
	weightedTime              uint64
	flushValid                bool
	query                     uint64 // Windows elapsed counter time; unused on Linux
	at                        time.Time
}
type diskCounter struct{ previous map[string]diskReading }

// Only whole, device-backed disks with no lower-layer devices are included.
// Partitions, RAID/device-mapper stacks, loop/zram and MMC boot areas would
// otherwise double-count I/O or describe virtual storage rather than disks.
func physicalDisks(root string) map[string]string {
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil
	}
	out := map[string]string{}
	for _, entry := range entries {
		name := entry.Name()
		path := filepath.Join(root, name)
		if strings.HasPrefix(name, "mmcblk") && (strings.Contains(name, "boot") || strings.Contains(name, "rpmb")) {
			continue
		}
		if _, err := os.Stat(filepath.Join(path, "device")); err != nil {
			continue
		}
		if _, err := os.Stat(filepath.Join(path, "partition")); err == nil {
			continue
		}
		slaves, err := os.ReadDir(filepath.Join(path, "slaves"))
		if err != nil || len(slaves) != 0 {
			continue
		}
		dev, err := os.ReadFile(filepath.Join(path, "dev"))
		if err != nil {
			continue
		}
		seq, _ := os.ReadFile(filepath.Join(path, "diskseq"))
		out[name] = strings.TrimSpace(string(dev)) + ":" + strings.TrimSpace(string(seq))
	}
	return out
}
func (d *diskCounter) sample(now time.Time, devices map[string]string, raw string) []DiskSample {
	counters := map[string]diskReading{}
	for _, line := range strings.Split(raw, "\n") {
		f := strings.Fields(line)
		if len(f) < 14 {
			continue
		}
		if _, ok := devices[f[2]]; !ok {
			continue
		}
		var c diskReading
		valid := true
		for _, field := range []struct {
			index int
			value *uint64
		}{{3, &c.readOps}, {5, &c.readSectors}, {6, &c.readTime}, {7, &c.writeOps}, {9, &c.writeSectors}, {10, &c.writeTime}, {12, &c.busy}, {13, &c.weightedTime}} {
			value, err := strconv.ParseUint(f[field.index], 10, 64)
			if err != nil {
				valid = false
				break
			}
			*field.value = value
		}
		if len(f) >= 20 {
			var opsErr, timeErr error
			c.flushOps, opsErr = strconv.ParseUint(f[18], 10, 64)
			c.flushTime, timeErr = strconv.ParseUint(f[19], 10, 64)
			c.flushValid = opsErr == nil && timeErr == nil
		}
		if valid {
			counters[f[2]] = c
		}
	}
	next := map[string]diskReading{}
	out := make([]DiskSample, 0, len(devices))
	for name, identity := range devices {
		p := DiskSample{Name: name}
		if cur, ok := counters[name]; ok {
			prev, exists := d.previous[name]
			elapsed := now.Sub(prev.at).Seconds()
			if exists && prev.identity == identity && elapsed > 0 && elapsed <= 30 && cur.busy >= prev.busy {
				p.Utilization = percent(float64(cur.busy-prev.busy) / 10 / elapsed)
				if cur.readSectors >= prev.readSectors && cur.writeSectors >= prev.writeSectors && cur.readOps >= prev.readOps && cur.readTime >= prev.readTime {
					read, write := (cur.readSectors-prev.readSectors)*512, (cur.writeSectors-prev.writeSectors)*512
					p.ReadBytes, p.WriteBytes = &read, &write
					if cur.readOps > prev.readOps {
						latency := float64(cur.readTime-prev.readTime) / float64(cur.readOps-prev.readOps)
						p.ReadLatencyMS = &latency
					}
				}
				// Weighted I/O time divided by elapsed time is average in-flight
				// request count, distinct from the single-device busy percentage.
				if cur.weightedTime >= prev.weightedTime && cur.writeOps >= prev.writeOps && cur.writeTime >= prev.writeTime && cur.readOps >= prev.readOps && cur.readTime >= prev.readTime {
					if cur.writeOps > prev.writeOps {
						latency := float64(cur.writeTime-prev.writeTime) / float64(cur.writeOps-prev.writeOps)
						p.WriteLatencyMS = &latency
					}
					if cur.flushValid && prev.flushValid && cur.flushOps >= prev.flushOps && cur.flushTime >= prev.flushTime {
						if cur.flushOps > prev.flushOps {
							latency := float64(cur.flushTime-prev.flushTime) / float64(cur.flushOps-prev.flushOps)
							p.FlushLatencyMS = &latency
						}
						depth := float64(cur.weightedTime-prev.weightedTime) / (1000 * elapsed)
						p.QueueDepth = &depth
					}
				}
			}
			cur.identity, cur.at = identity, now
			next[name] = cur
		}
		out = append(out, p)
	}
	d.previous = next
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

// ResourceSampler exposes the same physical-disk and network readings used by
// the dashboard to the background governor. Each caller owns its history; the
// disk and network readers are platform-specific (sampler_*.go).
type ResourceSampler struct {
	disks   diskCounter
	network networkCounter
}

func (s *ResourceSampler) Read(now time.Time) (disk, network float64, disks []DiskSample) {
	disks = s.disks.read(now)
	for _, d := range disks {
		if d.Utilization != nil {
			disk = max(disk, *d.Utilization)
		}
	}
	_, in, out := s.network.read(now)
	if in != nil {
		network += *in
	}
	if out != nil {
		network += *out
	}
	return
}
