//go:build linux

// Platform: Linux (native DEB/RPM service and the Docker image). Docker is
// detected at runtime by inContainer and reports cgroup-scoped readings.

package metrics

import (
	"os"
	"path/filepath"
	"strings"
	"time"
)

func (s *Sampler) Read(now time.Time) Sample {
	container := inContainer()
	out := Sample{At: now.Unix(), NetworkScope: "server", DiskScope: "server"}
	if container {
		out.NetworkScope = "container"
	}
	if raw, err := os.ReadFile(filepath.Join(s.proc, "stat")); err == nil {
		out.CPU, out.CPUCores = s.cpu.sample(string(raw), allowedCPUs(s.cgroup))
	}
	out.CPULoad = loadAverage(s.proc)
	out.CPUPressure = pressure(filepath.Join(s.proc, "pressure", "cpu"))
	if m, ok := memoryUsage(s.proc, s.cgroup, container); ok && m.limit > 0 {
		out.MemoryUsedBytes, out.MemoryLimitBytes, out.MemoryLimited = &m.used, &m.limit, m.limited
		out.RAM = percent(100 * float64(m.used) / float64(m.limit))
	}
	out.NetworkInterface, out.IngressMbps, out.EgressMbps = s.network.read(now)
	diskstats, _ := os.ReadFile(filepath.Join(s.proc, "diskstats"))
	read, write, ok := uint64(0), uint64(0), false
	if container {
		if read, write, ok = cgroupIO(s.cgroup); ok {
			out.DiskScope = "container"
		}
	}
	if !ok {
		read, write = physicalIO(string(diskstats), physicalDisks("/sys/block"))
	}
	out.DiskReadMBps, out.DiskWriteMBps = s.io.sample(now, out.DiskScope, read, write)
	out.IOPressure = pressure(filepath.Join(s.proc, "pressure", "io"))
	if container {
		mountInfo, _ := os.ReadFile(filepath.Join(s.proc, "self", "mountinfo"))
		cgroupIO, _ := os.ReadFile(filepath.Join(s.cgroup, "io.stat"))
		paths := map[string][]string{"config": {s.storage}, "media": s.media}
		out.DiskMounts = s.mountIO.sample(now, mountDevices(string(mountInfo), paths, filepath.Join("/sys", "class", "block"), string(cgroupIO), string(diskstats)), string(cgroupIO), string(diskstats))
	}
	s.readCapacity(&out)
	return out
}

func (d *diskCounter) read(now time.Time) []DiskSample {
	raw, _ := os.ReadFile("/proc/diskstats")
	result := d.sample(now, physicalDisks("/sys/block"), string(raw))
	for i := range result {
		rotation, err := os.ReadFile(filepath.Join("/sys/block", result[i].Name, "queue/rotational"))
		result[i].SolidState = err == nil && strings.TrimSpace(string(rotation)) == "0"
	}
	return result
}

func (n *networkCounter) read(now time.Time) (string, *float64, *float64) {
	v4, _ := os.ReadFile("/proc/net/route")
	v6, _ := os.ReadFile("/proc/net/ipv6_route")
	dev, _ := os.ReadFile("/proc/net/dev")
	iface := defaultInterface(string(v4), string(v6))
	in, out := n.sample(now, iface, string(dev))
	return iface, in, out
}
