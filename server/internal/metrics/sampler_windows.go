//go:build windows

// Platform: Windows (native server and service).

package metrics

import (
	"sort"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/winsys"
)

// maxPhysicalDrives bounds the \\.\PhysicalDriveN probe; numbers can have gaps.
const maxPhysicalDrives = 32

// Read samples Windows host counters. Windows has no load average or pressure
// stall information, so CPULoad, CPUPressure and IOPressure stay NULL.
func (s *Sampler) Read(now time.Time) Sample {
	out := Sample{At: now.Unix(), NetworkScope: "server", DiskScope: "server"}
	if cpus, err := winsys.ProcessorTimes(); err == nil {
		current := make(map[int]cpuTicks, len(cpus))
		for i, p := range cpus {
			current[i] = cpuTicks{total: p.Total, idle: p.Idle}
		}
		out.CPU, out.CPUCores = s.cpu.update(current, cpuTicks{}, false)
	}
	if available, total, err := winsys.Memory(); err == nil && total > 0 && available <= total {
		used, limit := int64(total-available), int64(total)
		out.MemoryUsedBytes, out.MemoryLimitBytes = &used, &limit
		out.RAM = percent(100 * float64(used) / float64(limit))
	}
	out.NetworkInterface, out.IngressMbps, out.EgressMbps = s.network.read(now)
	var read, write uint64
	disks := winsys.Disks(maxPhysicalDrives)
	for _, d := range disks {
		read, write = read+d.Read, write+d.Write
	}
	if len(disks) > 0 {
		out.DiskReadMBps, out.DiskWriteMBps = s.io.sample(now, out.DiskScope, read, write)
	} else {
		s.io = ioCounter{}
	}
	s.readCapacity(&out)
	return out
}

// read reports each physical drive's busy share of the elapsed query time.
func (d *diskCounter) read(now time.Time) []DiskSample {
	disks := winsys.Disks(maxPhysicalDrives)
	next := make(map[string]diskReading, len(disks))
	out := make([]DiskSample, 0, len(disks))
	for _, disk := range disks {
		p := DiskSample{Name: disk.Name}
		prev, ok := d.previous[disk.Name]
		if ok && prev.identity == disk.Identity && now.Sub(prev.at) <= 30*time.Second && disk.Query > prev.query && disk.Busy >= prev.busy {
			p.Utilization = percent(100 * float64(disk.Busy-prev.busy) / float64(disk.Query-prev.query))
		}
		next[disk.Name] = diskReading{identity: disk.Identity, busy: disk.Busy, query: disk.Query, at: now}
		out = append(out, p)
	}
	d.previous = next
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (n *networkCounter) read(now time.Time) (string, *float64, *float64) {
	iface, err := winsys.DefaultInterface()
	if err != nil || iface.Name == "" {
		*n = networkCounter{}
		return "", nil, nil
	}
	in, out := n.rate(now, iface.Name, iface.Rx, iface.Tx)
	return iface.Name, in, out
}
