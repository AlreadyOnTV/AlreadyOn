package governor

import (
	"strings"

	"github.com/alreadyonapp/alreadyon/server/internal/metrics"
)

// A process read counter is meaningful only for a known set of backing physical
// disks. For example, one logical read on a healthy RAID5 spans its members.
// The counters are an attribution signal, not a subtraction of disk busy time.
type backgroundDiskRead struct {
	group string
	bytes uint64
}

func (g *Governor) backgroundDiskReadsLocked() []backgroundDiskRead {
	var reads []backgroundDiskRead
	for t := range g.tickets {
		if t.pgid == 0 {
			continue
		}
		bytes, group, ok := processDiskRead(t.pgid)
		if ok && t.readValid && bytes >= t.readBytes && group != "" && (group == t.readGroup || t.readBytes == 0) {
			reads = append(reads, backgroundDiskRead{group, bytes - t.readBytes})
		}
		t.readBytes, t.readGroup, t.readValid = bytes, group, ok
	}
	return reads
}

// Allow sequential background readers to fill their own disk only if every
// busy disk can be accounted for by a disjoint, known device group. Writes,
// significant unclassified reads, high read latency or incomplete counters
// retain the ordinary disk-pressure gate. OS idle I/O priority remains active.
func backgroundOwnsBusyDisks(disks []metrics.DiskSample, reads []backgroundDiskRead) bool {
	groups := map[string]uint64{}
	owners := map[string]string{}
	for _, r := range reads {
		if r.bytes == 0 || r.group == "" {
			continue
		}
		groups[r.group] += r.bytes
		for _, name := range strings.Split(r.group, ",") {
			if previous := owners[name]; previous != "" && previous != r.group {
				return false // overlapping storage stacks cannot be counted twice
			}
			owners[name] = r.group
		}
	}
	busyGroups := map[string]bool{}
	byName := map[string]metrics.DiskSample{}
	for _, d := range disks {
		byName[d.Name] = d
		if d.Utilization != nil && *d.Utilization >= HighPercent {
			group := owners[d.Name]
			if group == "" {
				return false
			}
			busyGroups[group] = true
		}
	}
	for group := range busyGroups {
		var hostRead, hostWrite uint64
		for _, name := range strings.Split(group, ",") {
			d, ok := byName[name]
			if !ok || d.Utilization == nil || d.ReadBytes == nil || d.WriteBytes == nil {
				return false
			}
			if *d.Utilization >= HighPercent && (*d.ReadBytes == 0 || d.ReadLatencyMS == nil) {
				return false // a busy device without measured read completions is ambiguous
			}
			if d.ReadLatencyMS != nil && *d.ReadLatencyMS > 50 {
				return false
			}
			hostRead += *d.ReadBytes
			hostWrite += *d.WriteBytes
		}
		// Account for interval skew and small foreground reads; a material
		// competing write or a fifth of unclassified reads warrants yielding.
		if hostRead == 0 || float64(groups[group]) < .8*float64(hostRead) || float64(hostWrite) > max(1<<20, .05*float64(hostRead)) {
			return false
		}
	}
	return len(busyGroups) > 0
}
